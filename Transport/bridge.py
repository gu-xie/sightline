#!/usr/bin/env python3
"""Sightline private ephemeral WebRTC transport peer.

Communicates exclusively over inherited stdin/stdout binary frames.
No media capture, no HTTP signaling, no API keys, no disk logging.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import signal
import sys
import threading
from collections import deque

import av
from aiortc import (
    RTCConfiguration,
    RTCPeerConnection,
    RTCRtpSender,
    RTCSessionDescription,
)
from aiortc.exceptions import InvalidStateError, OperationError
from aiortc.mediastreams import MediaStreamError
from media_tracks import (
    AUDIO_FRAME_BYTES,
    AUDIO_RATE,
    DEFAULT_VIDEO_MIN_INTERVAL,
    ScreenInputTrack,
    VoiceInputTrack,
)
from protocol import (
    HEADER_SIZE,
    FrameKind,
    ProtocolError,
    decode_media_gate,
    decode_video_nv12,
    encode_frame,
    parse_header,
    sanitize_error,
)

PLAYBACK_BUFFER_BYTES = AUDIO_FRAME_BYTES * 5
MAX_PENDING_EVENTS = 64
MAX_OUTBOUND_CONTROL_FRAMES = 256
PARENT_WATCHDOG_INTERVAL = 1.0


class _PipeWriter:
    """Non-blocking prioritized writer to the private stdout IPC descriptor.

    Control frames always preempt playback audio, and playback audio is bounded
    to ~100 ms so a slow consumer never causes memory growth or stalls control traffic.
    """

    def __init__(self, fd: int, loop: asyncio.AbstractEventLoop) -> None:
        self._fd = fd
        self._loop = loop
        self._control: deque[bytes] = deque()
        self._audio: deque[bytes] = deque()
        self._audio_bytes = 0
        self._closed = False
        self._wake = threading.Condition()
        self._thread = threading.Thread(
            target=self._run, name="sightline-ipc-writer", daemon=True
        )
        self._thread.start()

    def send_control(self, kind: FrameKind, payload: bytes = b"") -> None:
        frame = encode_frame(kind, payload)
        with self._wake:
            if self._closed:
                return
            if len(self._control) >= MAX_OUTBOUND_CONTROL_FRAMES:
                # Never keep streaming while silently losing a tool or session event.
                self._control.clear()
                frame = encode_frame(
                    FrameKind.FAILURE, b"Transport control queue is full"
                )
            self._control.append(frame)
            self._wake.notify()

    def send_audio(self, pcm: bytes) -> None:
        if not pcm:
            return
        frame = encode_frame(FrameKind.REMOTE_AUDIO, pcm)
        with self._wake:
            if self._closed:
                return
            self._audio.append(frame)
            self._audio_bytes += len(pcm)
            while self._audio_bytes > PLAYBACK_BUFFER_BYTES and len(self._audio) > 1:
                dropped = self._audio.popleft()
                self._audio_bytes -= max(0, len(dropped) - HEADER_SIZE)
            self._wake.notify()

    def clear_audio(self) -> None:
        with self._wake:
            self._audio.clear()
            self._audio_bytes = 0

    def close(self) -> None:
        with self._wake:
            if self._closed:
                return
            self._closed = True
            self._audio.clear()
            self._audio_bytes = 0
            self._wake.notify()
        self._thread.join(timeout=0.5)
        try:
            os.close(self._fd)
        except OSError:
            pass

    def _run(self) -> None:
        try:
            while True:
                with self._wake:
                    while not self._control and not self._audio and not self._closed:
                        self._wake.wait()
                    if self._control:
                        chunk = self._control.popleft()
                    elif self._audio and not self._closed:
                        chunk = self._audio.popleft()
                        self._audio_bytes = max(
                            0, self._audio_bytes - max(0, len(chunk) - HEADER_SIZE)
                        )
                    elif self._closed:
                        return
                    else:
                        continue
                view = memoryview(chunk)
                while view:
                    written = os.write(self._fd, view)
                    if written <= 0:
                        return
                    view = view[written:]
        except OSError:
            return


def _guard_sender(sender: RTCRtpSender) -> None:
    """Drop a superseded frame even if a gate changed during native encoding.

    aiortc 1.17.2 awaits the encoder off-thread and treats MediaStreamError as
    an instruction to park until a *future* replacement. A detached track can
    finish after its replacement. Adapt this sender only, leaving aiortc's
    packetization, clocks and codec handling intact. Re-test on any upgrade.
    """
    encode = sender._next_encoded_frame

    async def guarded(codec, track):
        generation = track.generation
        try:
            result = await encode(codec, track)
        except MediaStreamError:
            if sender.track is not track:
                return None
            raise
        if (
            sender.track is not track
            or track.readyState != "live"
            or track.generation != generation
        ):
            return None
        return result

    sender._next_encoded_frame = guarded


class WebRTCBridge:
    """Single-session ephemeral WebRTC peer bridging Swift IPC to aiortc."""

    def __init__(
        self,
        writer: _PipeWriter,
        *,
        video_min_interval: float = DEFAULT_VIDEO_MIN_INTERVAL,
    ) -> None:
        self._writer = writer
        self._video_min_interval = video_min_interval
        self._pc: RTCPeerConnection | None = None
        self._events = None
        self._voice: VoiceInputTrack | None = None
        self._video_tx = None
        self._screen: ScreenInputTrack | None = None
        self._audio_rx_task: asyncio.Task[None] | None = None
        self._pending_events: deque[str] = deque()

        # Media gates start strictly off until Swift sends MEDIA_GATE.
        self._mic_enabled = False
        self._video_enabled = False
        self._playback_enabled = False
        self._generation = 0

        self._gate_lock = asyncio.Lock()
        self._failed = False
        self._closing = False
        self.done = asyncio.Event()

    def _emit_failure(self, message: str) -> None:
        if self._failed or self._closing:
            return
        self._failed = True
        safe = sanitize_error(message)
        self._writer.send_control(FrameKind.FAILURE, safe.encode("utf-8"))
        self.done.set()

    def _emit_state(self, **fields: object) -> None:
        if self._closing:
            return
        payload = json.dumps(fields, separators=(",", ":")).encode("utf-8")
        self._writer.send_control(FrameKind.STATE, payload)

    async def handle_frame(self, kind: FrameKind, payload: bytes) -> None:
        if self._closing or self._failed:
            return

        if kind == FrameKind.PING:
            self._writer.send_control(FrameKind.PONG, payload)
            return

        if kind == FrameKind.SHUTDOWN:
            self.done.set()
            return

        if kind == FrameKind.OFFER:
            await self._handle_offer(payload)
            return

        if kind == FrameKind.ANSWER:
            await self._handle_answer(payload)
            return

        if kind == FrameKind.MEDIA_GATE:
            mic, video, playback, generation = decode_media_gate(payload)
            await self._handle_media_gate(mic, video, playback, generation)
            return

        if kind == FrameKind.EVENT:
            self._handle_outbound_event(payload)
            return

        if kind == FrameKind.AUDIO:
            if self._mic_enabled and self._voice is not None:
                self._voice.push(payload)
            return

        if kind == FrameKind.VIDEO_NV12:
            if not self._video_enabled or self._screen is None:
                return
            width, height, generation, body = decode_video_nv12(payload)
            if generation != self._generation:
                return
            self._screen.push(bytes(body), width, height, generation)
            return

    async def _handle_offer(self, payload: bytes) -> None:
        if self._pc is not None:
            self._emit_failure("Offer already created for this bridge session")
            return

        if payload:
            try:
                opts = json.loads(payload.decode("utf-8"))
                if isinstance(opts, dict):
                    if "video_min_interval" in opts:
                        val = float(opts["video_min_interval"])
                        if 0.0 <= val <= 10.0:
                            self._video_min_interval = val
                    if opts.get("loopback_only") is True:
                        import aioice.ice

                        aioice.ice.get_host_addresses = lambda use_ipv4, use_ipv6: (
                            ["127.0.0.1"] if use_ipv4 else ["::1"]
                        )
            except (UnicodeDecodeError, json.JSONDecodeError, ValueError, TypeError):
                raise ProtocolError("Invalid offer options payload") from None

        pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self._pc = pc

        dc = pc.createDataChannel("oai-events")
        self._events = dc

        @dc.on("open")
        def _on_dc_open() -> None:
            self._flush_pending_events()
            self._emit_state(type="data_channel_open")

        @dc.on("message")
        def _on_dc_message(msg: object) -> None:
            if self._closing:
                return
            if isinstance(msg, str):
                data = msg.encode("utf-8")
            elif isinstance(msg, (bytes, bytearray)):
                data = bytes(msg)
            else:
                return
            try:
                self._writer.send_control(FrameKind.REMOTE_EVENT, data)
            except ProtocolError:
                self._emit_failure("Remote event exceeds maximum frame size")

        @dc.on("close")
        def _on_dc_close() -> None:
            self._emit_failure("The WebRTC data channel closed")

        self._voice = VoiceInputTrack()
        self._voice.set_enabled(self._mic_enabled)
        _guard_sender(pc.addTrack(self._voice))

        video_tx = pc.addTransceiver("video", direction="sendonly")
        h264_codecs = [
            c
            for c in RTCRtpSender.getCapabilities("video").codecs
            if c.mimeType.lower() == "video/h264"
        ]
        if h264_codecs:
            video_tx.setCodecPreferences(h264_codecs)
        _guard_sender(video_tx.sender)
        self._video_tx = video_tx

        @pc.on("track")
        def _on_track(track) -> None:
            if track.kind == "audio":
                if self._audio_rx_task is not None and not self._audio_rx_task.done():
                    self._audio_rx_task.cancel()
                self._audio_rx_task = asyncio.create_task(
                    self._pump_remote_audio(track)
                )

        @pc.on("connectionstatechange")
        def _on_state_change() -> None:
            state = pc.connectionState
            self._emit_state(type="connection_state", state=state)
            if state in ("failed", "closed"):
                self._emit_failure(f"WebRTC connection {state}")

        offer = await pc.createOffer()
        await pc.setLocalDescription(offer)
        sdp = pc.localDescription.sdp
        self._writer.send_control(FrameKind.OFFER_SDP, sdp.encode("utf-8"))

        # If Swift enabled video before offer completed, attach cleanly now.
        if self._video_enabled:
            async with self._gate_lock:
                if self._video_enabled and self._screen is None:
                    await self._attach_video_locked()

    async def _handle_answer(self, payload: bytes) -> None:
        if self._pc is None:
            self._emit_failure("Received answer before offer")
            return
        try:
            sdp = payload.decode("utf-8")
        except UnicodeDecodeError:
            self._emit_failure("SDP answer is not valid UTF-8")
            return
        if not sdp.strip():
            self._emit_failure("SDP answer is empty")
            return
        try:
            await self._pc.setRemoteDescription(
                RTCSessionDescription(sdp=sdp, type="answer")
            )
        except (
            InvalidStateError,
            OperationError,
            ValueError,
            TypeError,
            AssertionError,
        ) as exc:
            self._emit_failure(f"Invalid SDP answer: {type(exc).__name__}")
            return
        self._flush_pending_events()

    async def _handle_media_gate(
        self, mic: bool, video: bool, playback: bool, generation: int
    ) -> None:
        async with self._gate_lock:
            self._generation = generation
            self._mic_enabled = mic
            self._playback_enabled = playback

            if self._voice is not None:
                self._voice.set_enabled(mic)
            if not playback:
                self._writer.clear_audio()

            prev_video = self._video_enabled
            self._video_enabled = video

            if not video:
                await self._detach_video_locked()
            elif not prev_video or (
                self._screen is not None and self._screen.generation != generation
            ):
                # Re-attach a fresh track for the new generation so no stale frame can leak.
                await self._detach_video_locked()
                if self._video_tx is not None:
                    await self._attach_video_locked()

    async def _detach_video_locked(self) -> None:
        old = self._screen
        self._screen = None
        if self._video_tx is not None:
            self._video_tx.sender.replaceTrack(None)
        if old is not None:
            old.stop()
            await old.wait_stopped_idle()

    async def _attach_video_locked(self) -> None:
        if self._video_tx is None or self._closing:
            return
        track = ScreenInputTrack(
            generation=self._generation,
            min_interval=self._video_min_interval,
        )
        self._screen = track
        self._video_tx.sender.replaceTrack(track)

    def _handle_outbound_event(self, payload: bytes) -> None:
        try:
            text = payload.decode("utf-8")
        except UnicodeDecodeError:
            self._emit_failure("Outbound event is not valid UTF-8")
            return
        dc = self._events
        if dc is not None and dc.readyState == "open":
            try:
                dc.send(text)
            except (InvalidStateError, OperationError, ValueError, OSError) as exc:
                self._emit_failure(f"Data channel send failed: {type(exc).__name__}")
        elif dc is None or dc.readyState == "connecting":
            if len(self._pending_events) >= MAX_PENDING_EVENTS:
                self._emit_failure("Too many pending data channel events")
                return
            self._pending_events.append(text)
        else:
            self._emit_failure("The WebRTC data channel is unavailable")

    def _flush_pending_events(self) -> None:
        dc = self._events
        if dc is None or dc.readyState != "open":
            return
        while self._pending_events:
            text = self._pending_events.popleft()
            try:
                dc.send(text)
            except (InvalidStateError, OperationError, ValueError, OSError) as exc:
                self._emit_failure(f"Data channel send failed: {type(exc).__name__}")
                return

    async def _pump_remote_audio(self, track) -> None:
        resampler = av.AudioResampler(format="s16", layout="mono", rate=AUDIO_RATE)
        try:
            while not self._closing:
                in_frame = await track.recv()
                if not self._playback_enabled:
                    continue
                for out_frame in resampler.resample(in_frame):
                    if not self._playback_enabled or self._closing:
                        break
                    pcm = bytes(out_frame.planes[0])[: out_frame.samples * 2]
                    if pcm:
                        self._writer.send_audio(pcm)
        except asyncio.CancelledError:
            return
        except MediaStreamError:
            return
        except (av.FFmpegError, RuntimeError, ValueError, OSError) as exc:
            if not self._closing:
                self._emit_failure(f"Remote audio error: {type(exc).__name__}")

    async def close(self) -> None:
        self._closing = True
        self._mic_enabled = False
        self._video_enabled = False
        self._playback_enabled = False
        self._pending_events.clear()
        self._writer.clear_audio()

        if self._audio_rx_task is not None:
            self._audio_rx_task.cancel()
            await asyncio.gather(self._audio_rx_task, return_exceptions=True)
            self._audio_rx_task = None

        if self._screen is not None:
            self._screen.stop()
            self._screen = None
        if self._voice is not None:
            self._voice.stop()
            self._voice = None

        pc = self._pc
        self._pc = None
        if pc is not None:
            try:
                await asyncio.wait_for(pc.close(), timeout=2.0)
            except (TimeoutError, OSError, InvalidStateError):
                return


def _read_exact(fd: int, size: int) -> bytes | None:
    chunks = bytearray()
    while len(chunks) < size:
        data = os.read(fd, size - len(chunks))
        if not data:
            return None
        chunks.extend(data)
    return bytes(chunks)


def _stdin_reader_thread(
    in_fd: int,
    loop: asyncio.AbstractEventLoop,
    queue: asyncio.Queue[tuple[FrameKind, bytes] | None],
    on_error,
) -> None:
    """Dedicated blocking reader so binary IPC drains immediately off the event loop."""
    try:
        while True:
            header = _read_exact(in_fd, HEADER_SIZE)
            if header is None:
                asyncio.run_coroutine_threadsafe(queue.put(None), loop).result()
                return
            kind, length = parse_header(header, inbound_only=True)
            payload = b""
            if length > 0:
                payload_read = _read_exact(in_fd, length)
                if payload_read is None:
                    asyncio.run_coroutine_threadsafe(queue.put(None), loop).result()
                    return
                payload = payload_read
            # Backpressure the private pipe if the event loop stops consuming.
            asyncio.run_coroutine_threadsafe(queue.put((kind, payload)), loop).result()
    except ProtocolError as exc:
        loop.call_soon_threadsafe(on_error, str(exc))
        asyncio.run_coroutine_threadsafe(queue.put(None), loop).result()
    except OSError:
        asyncio.run_coroutine_threadsafe(queue.put(None), loop).result()


async def _parent_watchdog(initial_ppid: int, stop_event: asyncio.Event) -> None:
    """Exit immediately if parent process died and we were reparented."""
    while not stop_event.is_set():
        await asyncio.sleep(PARENT_WATCHDOG_INTERVAL)
        current = os.getppid()
        # A Linux container may legitimately run the supervisor as PID 1.
        # On macOS a child already orphaned before startup belongs to launchd.
        if current != initial_ppid or (sys.platform == "darwin" and current == 1):
            stop_event.set()
            return


def _isolate_stdio() -> tuple[int, int]:
    """Duplicate stdin/stdout to private FDs and point fd 0/1 to /dev/null."""
    in_fd = os.dup(0)
    out_fd = os.dup(1)
    os.set_inheritable(in_fd, False)
    os.set_inheritable(out_fd, False)
    devnull = os.open(os.devnull, os.O_RDWR)
    try:
        os.dup2(devnull, 0)
        os.dup2(devnull, 1)
    finally:
        os.close(devnull)
    return in_fd, out_fd


async def _run_bridge(in_fd: int, out_fd: int) -> int:
    loop = asyncio.get_running_loop()
    initial_ppid = os.getppid()
    writer = _PipeWriter(out_fd, loop)
    bridge = WebRTCBridge(writer)
    inbound: asyncio.Queue[tuple[FrameKind, bytes] | None] = asyncio.Queue(maxsize=8)

    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            loop.add_signal_handler(sig, bridge.done.set)
        except NotImplementedError:
            pass

    reader = threading.Thread(
        target=_stdin_reader_thread,
        args=(in_fd, loop, inbound, bridge._emit_failure),
        name="sightline-ipc-reader",
        daemon=True,
    )
    reader.start()
    watchdog = asyncio.create_task(_parent_watchdog(initial_ppid, bridge.done))

    async def dispatch_loop() -> None:
        while not bridge.done.is_set():
            item = await inbound.get()
            if item is None:
                bridge.done.set()
                return
            kind, payload = item
            try:
                await bridge.handle_frame(kind, payload)
            except ProtocolError as exc:
                bridge._emit_failure(str(exc))
                return
            except Exception as exc:  # noqa: BLE001 - never expose raw provider or library errors over IPC
                bridge._emit_failure(f"Bridge error: {type(exc).__name__}")
                return

    dispatcher = asyncio.create_task(dispatch_loop())
    try:
        await bridge.done.wait()
    finally:
        dispatcher.cancel()
        watchdog.cancel()
        await asyncio.gather(dispatcher, watchdog, return_exceptions=True)
        await bridge.close()
        writer.close()
        try:
            os.close(in_fd)
        except OSError:
            pass
    return 0


def main() -> int:
    # Silence noisy third-party logs; never write files to disk.
    logging.disable(logging.CRITICAL)
    av.logging.set_level(av.logging.PANIC)
    in_fd, out_fd = _isolate_stdio()
    try:
        return asyncio.run(_run_bridge(in_fd, out_fd))
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
