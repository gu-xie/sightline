#!/usr/bin/env python3
"""Local mock/loopback peer script implementing the Sightline LiveBridge wire protocol.

Used by Swift LiveTransportTests for deterministic offline testing without network
signaling, real APIs, or external dependencies. Supports:
  - Normal mock peer mode (echoes events, synthesizes 24kHz PCM16LE playback when
    playback gate is open, records received audio/NV12/media gates/env hygiene).
  - Real aiortc WebRTC loopback mode (when answer starts with 'v=0' and mode is 'webrtc'
    or via a dedicated helper): tests real DTLS/SRTP/Opus/H264/DataChannel end-to-end.
  - Deterministic fault modes selected via offer SDP/answer triggers or script wrapper.
"""

from __future__ import annotations

import asyncio
import json
import os
import sys
import time
from fractions import Fraction
from pathlib import Path

from protocol import (
    HEADER_SIZE,
    FrameKind,
    ProtocolError,
    decode_media_gate,
    decode_video_nv12,
    encode_frame,
    parse_header,
)


def _read_exact(stream, size: int) -> bytes | None:
    buf = bytearray()
    while len(buf) < size:
        chunk = stream.read(size - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


def _write_frame(stream, kind: FrameKind, payload: bytes = b"") -> None:
    stream.write(encode_frame(kind, payload))
    stream.flush()


def _run_mock_sync(mode: str) -> int:
    stdin = sys.stdin.buffer
    stdout = sys.stdout.buffer

    mic = False
    video = False
    playback = False
    generation = 0
    audio_bytes_rx = 0
    video_frames_rx = 0
    last_video_dims: list[int] | None = None
    offered = False
    accepted = False

    if mode == "crash_on_start":
        sys.stderr.write("simulated startup crash sk-secret-1234567890\n")
        sys.stderr.flush()
        return 42

    if mode == "hang_offer":
        time.sleep(30)
        return 0

    if mode == "bad_frame":
        _read_exact(stdin, HEADER_SIZE)
        stdout.write(b"\x99\x01\x00\x00\x00\x00\x00\x00")
        stdout.flush()
        return 0

    while True:
        header = _read_exact(stdin, HEADER_SIZE)
        if header is None:
            return 0
        try:
            kind, length = parse_header(header, inbound_only=True)
        except ProtocolError as exc:
            _write_frame(stdout, FrameKind.FAILURE, str(exc).encode("utf-8"))
            return 1

        payload = b""
        if length > 0:
            read = _read_exact(stdin, length)
            if read is None:
                return 0
            payload = read

        if kind == FrameKind.PING:
            if mode == "drop_pong":
                # Data still flows while the control channel has stopped responding.
                _write_frame(stdout, FrameKind.REMOTE_AUDIO, bytes(960))
                continue
            _write_frame(stdout, FrameKind.PONG, payload)

        elif kind == FrameKind.SHUTDOWN:
            return 0

        elif kind == FrameKind.OFFER:
            offered = True
            if mode == "fail_offer":
                _write_frame(
                    stdout,
                    FrameKind.FAILURE,
                    b"Offer failed Authorization: Bearer secret_token_xyz",
                )
                return 1
            fake_sdp = (
                "v=0\r\n"
                "o=- 0 0 IN IP4 127.0.0.1\r\n"
                "s=SightlineMock\r\n"
                "t=0 0\r\n"
                "m=audio 9 UDP/TLS/RTP/SAVPF 96\r\n"
                "a=sendrecv\r\n"
                "m=video 9 UDP/TLS/RTP/SAVPF 99\r\n"
                "a=sendonly\r\n"
                "a=rtpmap:99 H264/90000\r\n"
            )
            _write_frame(stdout, FrameKind.OFFER_SDP, fake_sdp.encode("utf-8"))

        elif kind == FrameKind.ANSWER:
            if not offered:
                _write_frame(stdout, FrameKind.FAILURE, b"Answer before offer")
                return 1
            accepted = True
            answer_text = payload.decode("utf-8", errors="replace")
            if "FAIL_ON_ANSWER" in answer_text:
                _write_frame(
                    stdout,
                    FrameKind.FAILURE,
                    b"Simulated answer failure sk-test-9999999999",
                )
                return 1
            if "CRASH_ON_ANSWER" in answer_text:
                return 9
            ready = json.dumps(
                {
                    "type": "session.started",
                    "mock": True,
                    "env_keys": sorted(os.environ.keys()),
                    "has_openai_key": "OPENAI_API_KEY" in os.environ,
                }
            ).encode("utf-8")
            _write_frame(stdout, FrameKind.REMOTE_EVENT, ready)

        elif kind == FrameKind.MEDIA_GATE:
            mic, video, playback, generation = decode_media_gate(payload)
            ack = json.dumps(
                {
                    "type": "mock.gate",
                    "mic": mic,
                    "video": video,
                    "playback": playback,
                    "generation": generation,
                }
            ).encode("utf-8")
            _write_frame(stdout, FrameKind.REMOTE_EVENT, ack)
            if playback and accepted:
                # Emit one 20ms 24kHz mono PCM16LE synthetic frame (960 bytes, non-zero pattern).
                tone = b"\x00\x10" * 480
                _write_frame(stdout, FrameKind.REMOTE_AUDIO, tone)

        elif kind == FrameKind.EVENT:
            try:
                parsed = json.loads(payload.decode("utf-8"))
            except (ValueError, UnicodeError):
                parsed = {"raw": payload.decode("utf-8", errors="replace")}

            if isinstance(parsed, dict) and parsed.get("type") == "mock.stats":
                reply = json.dumps(
                    {
                        "type": "mock.stats.reply",
                        "mic": mic,
                        "video": video,
                        "playback": playback,
                        "generation": generation,
                        "audio_bytes_rx": audio_bytes_rx,
                        "video_frames_rx": video_frames_rx,
                        "last_video_dims": last_video_dims,
                    }
                ).encode("utf-8")
                _write_frame(stdout, FrameKind.REMOTE_EVENT, reply)
            elif isinstance(parsed, dict) and parsed.get("type") == "mock.emit_audio":
                count = int(parsed.get("frames", 1))
                for i in range(max(1, min(count, 10))):
                    sample = ((i + 1) * 1000).to_bytes(2, "little", signed=True)
                    _write_frame(stdout, FrameKind.REMOTE_AUDIO, sample * 480)
            elif isinstance(parsed, dict) and parsed.get("type") == "session.close":
                reply = json.dumps({"type": "session.closed"}).encode("utf-8")
                _write_frame(stdout, FrameKind.REMOTE_EVENT, reply)
            else:
                echo = json.dumps({"type": "mock.echo", "echo": parsed}).encode("utf-8")
                _write_frame(stdout, FrameKind.REMOTE_EVENT, echo)

        elif kind == FrameKind.AUDIO:
            if mic:
                audio_bytes_rx += len(payload)

        elif kind == FrameKind.VIDEO_NV12 and video:
            w, h, gen, _body = decode_video_nv12(payload)
            if gen == generation:
                video_frames_rx += 1
                last_video_dims = [w, h]


async def _run_real_webrtc_loopback() -> int:
    """Real aiortc loopback peer: runs WebRTCBridge wired to an in-process remote RTCPeerConnection.

    Allows Swift LiveBridge to exercise the real bridge.py WebRTC stack (ICE, DTLS, SRTP,
    Opus 24kHz audio, H.264 NV12 video + pause/resume replaceTrack, oai-events data channel)
    entirely offline with zero network signaling.
    """
    import aioice.ice
    import av
    from aiortc import (
        AudioStreamTrack,
        RTCConfiguration,
        RTCPeerConnection,
        RTCSessionDescription,
    )
    from aiortc.mediastreams import MediaStreamError
    from bridge import WebRTCBridge, _isolate_stdio, _PipeWriter, _stdin_reader_thread
    from protocol import FrameKind

    # Restrict offline loopback peer ICE candidates to 127.0.0.1 for deterministic CI/VPN runs.
    aioice.ice.get_host_addresses = lambda use_ipv4, use_ipv6: (
        ["127.0.0.1"] if use_ipv4 else ["::1"]
    )
    av.logging.set_level(av.logging.PANIC)
    in_fd, out_fd = _isolate_stdio()
    loop = asyncio.get_running_loop()
    writer = _PipeWriter(out_fd, loop)
    bridge = WebRTCBridge(writer, video_min_interval=0.05)

    remote_pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))
    remote_dc_holder: dict[str, object] = {}
    remote_stats = {
        "audio_frames": 0,
        "nonzero_audio_frames": 0,
        "video_frames": 0,
        "video_luma": [],
    }
    remote_tasks: list[asyncio.Task[None]] = []

    class RemoteToneTrack(AudioStreamTrack):
        def __init__(self) -> None:
            super().__init__()
            self._pts = 0
            self._sample = (3000).to_bytes(2, "little", signed=True) * 480

        async def recv(self) -> av.AudioFrame:
            await asyncio.sleep(0.02)
            frame = av.AudioFrame(format="s16", layout="mono", samples=480)
            frame.planes[0].update(self._sample)
            frame.pts = self._pts
            frame.sample_rate = 24000
            frame.time_base = Fraction(1, 24000)
            self._pts += 480
            return frame

    remote_pc.addTrack(RemoteToneTrack())

    @remote_pc.on("datachannel")
    def _on_dc(channel) -> None:
        remote_dc_holder["dc"] = channel

        @channel.on("message")
        def _on_msg(msg: object) -> None:
            text = msg if isinstance(msg, str) else bytes(msg).decode("utf-8")
            obj = json.loads(text)
            if obj.get("type") == "loopback.stats":
                channel.send(
                    json.dumps({"type": "loopback.stats.reply", **remote_stats})
                )
            elif obj.get("type") == "session.close":
                channel.send(json.dumps({"type": "session.closed"}))
            else:
                channel.send(json.dumps({"type": "loopback.echo", "echo": obj}))

    @remote_pc.on("track")
    def _on_remote_track(track) -> None:
        async def _consume() -> None:
            resampler = (
                av.AudioResampler(format="s16", layout="mono", rate=24000)
                if track.kind == "audio"
                else None
            )
            try:
                while True:
                    frame = await track.recv()
                    if track.kind == "video":
                        y_sample = int(bytes(frame.planes[0])[0])
                        remote_stats["video_frames"] += 1
                        remote_stats["video_luma"].append(y_sample)
                    elif resampler is not None:
                        for rf in resampler.resample(frame):
                            pcm = bytes(rf.planes[0])[: rf.samples * 2]
                            remote_stats["audio_frames"] += 1
                            if any(b != 0 for b in pcm):
                                remote_stats["nonzero_audio_frames"] += 1
            except MediaStreamError:
                return

        remote_tasks.append(asyncio.create_task(_consume()))

    inbound: asyncio.Queue[tuple[FrameKind, bytes] | None] = asyncio.Queue()
    import threading

    reader = threading.Thread(
        target=_stdin_reader_thread,
        args=(in_fd, loop, inbound, bridge._emit_failure),
        daemon=True,
    )
    reader.start()

    # Intercept OFFER so we can auto-generate a real SDP answer when Swift sends
    # "LOOPBACK_AUTO_ANSWER" as its answer, OR accept a real SDP answer directly.
    last_offer_sdp: list[str] = []
    orig_send_control = writer.send_control

    def _capture_send_control(kind: FrameKind, payload: bytes = b"") -> None:
        if kind == FrameKind.OFFER_SDP:
            last_offer_sdp.append(payload.decode("utf-8"))
        orig_send_control(kind, payload)

    writer.send_control = _capture_send_control  # type: ignore[method-assign]

    async def dispatch() -> None:
        while not bridge.done.is_set():
            item = await inbound.get()
            if item is None:
                bridge.done.set()
                return
            kind, payload = item
            if kind == FrameKind.ANSWER and payload == b"LOOPBACK_AUTO_ANSWER":
                await remote_pc.setRemoteDescription(
                    RTCSessionDescription(sdp=last_offer_sdp[-1], type="offer")
                )
                ans = await remote_pc.createAnswer()
                await remote_pc.setLocalDescription(ans)
                payload = remote_pc.localDescription.sdp.encode("utf-8")
            await bridge.handle_frame(kind, payload)

    task = asyncio.create_task(dispatch())
    try:
        await bridge.done.wait()
    finally:
        task.cancel()
        for t in remote_tasks:
            t.cancel()
        await asyncio.gather(task, *remote_tasks, return_exceptions=True)
        await bridge.close()
        await remote_pc.close()
        writer.close()
        try:
            os.close(in_fd)
        except OSError:
            pass
    return 0


def main() -> int:
    # Mode can be selected via script filename suffix or argv[1] (defaults to 'mock').
    mode = sys.argv[1] if len(sys.argv) > 1 else "mock"
    stem = Path(sys.argv[0]).stem
    if stem.startswith("mock_"):
        suffix = stem[len("mock_") :]
        if suffix != "peer":
            mode = suffix
    if mode == "webrtc_loopback":
        return asyncio.run(_run_real_webrtc_loopback())
    return _run_mock_sync(mode)


if __name__ == "__main__":
    raise SystemExit(main())
