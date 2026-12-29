"""Offline deterministic and WebRTC loopback integration tests for Sightline Transport."""

from __future__ import annotations

import asyncio
import json
import math
import struct
import sys
import time
import unittest
from fractions import Fraction
from pathlib import Path
from types import SimpleNamespace

import av
from aiortc import (
    AudioStreamTrack,
    RTCConfiguration,
    RTCPeerConnection,
    RTCSessionDescription,
)
from aiortc.mediastreams import MediaStreamError

TRANSPORT_DIR = Path(__file__).resolve().parents[1]
if str(TRANSPORT_DIR) not in sys.path:
    sys.path.insert(0, str(TRANSPORT_DIR))

from bridge import WebRTCBridge, _guard_sender
from media_tracks import (
    AUDIO_FRAME_BYTES,
    AUDIO_FRAME_SAMPLES,
    AUDIO_MAX_BUFFER_BYTES,
    AUDIO_RATE,
    ScreenInputTrack,
    VoiceInputTrack,
    nv12_bytes_to_video_frame,
)
from protocol import (
    HEADER_SIZE,
    HEADER_STRUCT,
    MAX_AUDIO_BYTES,
    MAX_CONTROL_BYTES,
    PROTOCOL_VERSION,
    FrameKind,
    ProtocolError,
    decode_media_gate,
    decode_video_nv12,
    encode_frame,
    encode_media_gate,
    encode_video_nv12,
    parse_header,
    sanitize_error,
)


def make_nv12(
    width: int, height: int, y_val: int, u_val: int = 128, v_val: int = 128
) -> bytes:
    y_plane = bytes([y_val]) * (width * height)
    uv_plane = bytes([u_val, v_val]) * (width * height // 4)
    return y_plane + uv_plane


def make_sine_pcm24k(samples: int, freq_hz: float = 440.0, amp: int = 8000) -> bytes:
    out = bytearray(samples * 2)
    for i in range(samples):
        val = int(amp * math.sin(2.0 * math.pi * freq_hz * i / AUDIO_RATE))
        struct.pack_into("<h", out, i * 2, val)
    return bytes(out)


class TestProtocol(unittest.TestCase):
    def test_roundtrip_control_and_media_frames(self) -> None:
        gate_payload = encode_media_gate(True, False, True, 42)
        wire = encode_frame(FrameKind.MEDIA_GATE, gate_payload)
        kind, length = parse_header(wire[:HEADER_SIZE], inbound_only=True)
        self.assertEqual(kind, FrameKind.MEDIA_GATE)
        self.assertEqual(length, len(gate_payload))
        self.assertEqual(decode_media_gate(wire[HEADER_SIZE:]), (True, False, True, 42))

        nv12 = make_nv12(320, 240, 77)
        vpayload = encode_video_nv12(320, 240, 7, nv12)
        vwire = encode_frame(FrameKind.VIDEO_NV12, vpayload)
        vkind, vlen = parse_header(vwire[:HEADER_SIZE], inbound_only=True)
        self.assertEqual(vkind, FrameKind.VIDEO_NV12)
        self.assertEqual(vlen, len(vpayload))
        w, h, gen, body = decode_video_nv12(vwire[HEADER_SIZE:])
        self.assertEqual((w, h, gen), (320, 240, 7))
        self.assertEqual(bytes(body), nv12)

    def test_rejects_bad_version_kind_and_oversize(self) -> None:
        bad_ver = HEADER_STRUCT.pack(99, FrameKind.OFFER, 0, 0)
        with self.assertRaises(ProtocolError):
            parse_header(bad_ver)

        bad_dir = HEADER_STRUCT.pack(PROTOCOL_VERSION, FrameKind.OFFER_SDP, 0, 0)
        with self.assertRaises(ProtocolError):
            parse_header(bad_dir, inbound_only=True)

        oversized_ctrl = HEADER_STRUCT.pack(
            PROTOCOL_VERSION, FrameKind.EVENT, 0, MAX_CONTROL_BYTES + 1
        )
        with self.assertRaises(ProtocolError):
            parse_header(oversized_ctrl)

        oversized_audio = HEADER_STRUCT.pack(
            PROTOCOL_VERSION, FrameKind.AUDIO, 0, MAX_AUDIO_BYTES + 1
        )
        with self.assertRaises(ProtocolError):
            parse_header(oversized_audio)

        with self.assertRaises(ProtocolError):
            encode_video_nv12(321, 240, 1, bytes(321 * 240 * 3 // 2))

        with self.assertRaises(ProtocolError):
            decode_video_nv12(struct.pack("!III", 320, 240, 1) + b"\x00" * 10)

    def test_error_sanitization(self) -> None:
        raw = "HTTP failed\nAuthorization: Bearer abcdef1234567890 sk-proj-9999999999\tapi_key=xyz"
        safe = sanitize_error(raw)
        self.assertNotIn("\n", safe)
        self.assertNotIn("abcdef1234567890", safe)
        self.assertNotIn("sk-proj-9999999999", safe)
        self.assertNotIn("xyz", safe)
        self.assertIn("[redacted]", safe)
        self.assertLessEqual(len(sanitize_error("x" * 500, limit=80)), 80)


class TestVoiceInputTrack(unittest.IsolatedAsyncioTestCase):
    async def test_starts_gated_off_and_purges_on_mute(self) -> None:
        track = VoiceInputTrack()
        tone = make_sine_pcm24k(AUDIO_FRAME_SAMPLES)

        # Gated off initially: pushes must be ignored and recv returns silence.
        track.push(tone)
        self.assertEqual(track.buffered_bytes, 0)
        f0 = await track.recv()
        self.assertEqual(f0.sample_rate, AUDIO_RATE)
        self.assertEqual(f0.samples, AUDIO_FRAME_SAMPLES)
        self.assertEqual(
            bytes(f0.planes[0])[:AUDIO_FRAME_BYTES], bytes(AUDIO_FRAME_BYTES)
        )

        # Enable mic and push arbitrary chunk sizes (300 + 300 = 600 samples -> 480 + 120 tail).
        track.set_enabled(True)
        chunk = make_sine_pcm24k(300)
        track.push(chunk)
        track.push(chunk)
        f1 = await track.recv()
        raw1 = bytes(f1.planes[0])[:AUDIO_FRAME_BYTES]
        self.assertEqual(raw1, (chunk + chunk)[:AUDIO_FRAME_BYTES])

        # Gate off immediately purges remaining tail bytes.
        self.assertGreater(track.buffered_bytes, 0)
        track.set_enabled(False)
        self.assertEqual(track.buffered_bytes, 0)
        f2 = await track.recv()
        self.assertEqual(
            bytes(f2.planes[0])[:AUDIO_FRAME_BYTES], bytes(AUDIO_FRAME_BYTES)
        )
        track.stop()

    async def test_bounded_backlog_drops_oldest_audio(self) -> None:
        cap = AUDIO_FRAME_BYTES * 5
        track = VoiceInputTrack(max_buffer_bytes=cap)
        track.set_enabled(True)
        # Push 200ms (2x cap) with distinct markers per 20ms block.
        for marker in range(1, 11):
            block = struct.pack("<h", marker * 100) * AUDIO_FRAME_SAMPLES
            track.push(block)
        self.assertEqual(track.buffered_bytes, cap)
        self.assertEqual(track.dropped_bytes, cap)
        # First emitted block should be marker 6 (oldest 1..5 dropped).
        frame = await track.recv()
        first_sample = struct.unpack_from("<h", bytes(frame.planes[0]), 0)[0]
        self.assertEqual(first_sample, 600)
        track.stop()

    async def test_device_callback_bursts_and_partial_tail(self) -> None:
        track = VoiceInputTrack()
        track.set_enabled(True)
        self.assertGreaterEqual(AUDIO_MAX_BUFFER_BYTES, 38400)
        for value in (1, 2):
            track.push(bytes([value]) * 19200)
        self.assertEqual(track.dropped_bytes, 0)
        for value in (1, 2):
            for _ in range(20):
                self.assertEqual(track._pop_frame_bytes(), bytes([value]) * 960)
        track.push(b"\x01\x00" * 120)
        self.assertEqual(track._pop_frame_bytes(), b"\x01\x00" * 120 + bytes(720))
        track.stop()


class TestGates(unittest.IsolatedAsyncioTestCase):
    async def test_detachment_during_encode_and_end_of_old_track(self) -> None:
        for ended in (False, True):
            in_progress = asyncio.Event()
            finish = asyncio.Event()
            old = ScreenInputTrack(generation=1)

            async def encode(
                codec, track, in_progress=in_progress, finish=finish, ended=ended
            ):
                in_progress.set()
                await finish.wait()
                if ended:
                    raise MediaStreamError
                return b"stale"

            sender = SimpleNamespace(track=old, _next_encoded_frame=encode)
            _guard_sender(sender)
            result = asyncio.create_task(sender._next_encoded_frame(None, old))
            await in_progress.wait()
            old.stop()
            sender.track = ScreenInputTrack(generation=3)
            finish.set()
            self.assertIsNone(await result)
            sender.track.stop()

    async def test_channel_close_fails_live_once(self) -> None:
        sent = []
        writer = SimpleNamespace(
            send_control=lambda kind, payload: sent.append((kind, payload)),
            clear_audio=lambda: None,
        )
        bridge = WebRTCBridge(writer)
        bridge._events = SimpleNamespace(readyState="closed")
        bridge._handle_outbound_event(b"{}")
        self.assertTrue(bridge.done.is_set())
        bridge._handle_outbound_event(b"{}")
        self.assertEqual([kind for kind, _ in sent], [FrameKind.FAILURE])

    async def test_unexpected_remote_close_is_terminal(self) -> None:
        sent = []
        writer = SimpleNamespace(
            send_control=lambda kind, payload: sent.append((kind, payload)),
            clear_audio=lambda: None,
        )
        bridge = WebRTCBridge(writer)
        import aioice.ice

        original = aioice.ice.get_host_addresses
        self.addCleanup(setattr, aioice.ice, "get_host_addresses", original)
        try:
            await bridge._handle_offer(b'{"loopback_only":true}')
            bridge._events.emit("close")
            self.assertTrue(bridge.done.is_set())
            self.assertEqual(sent[-1][0], FrameKind.FAILURE)
        finally:
            await bridge.close()


class TestScreenInputTrack(unittest.IsolatedAsyncioTestCase):
    async def test_geometry_counts_as_a_frame_change(self) -> None:
        track = ScreenInputTrack(generation=1, min_interval=0)
        pixels = make_nv12(160, 120, 128)
        track.push(pixels, 160, 120, generation=1)
        await track.recv()
        self.assertTrue(track.push(pixels, 120, 160, generation=1))
        self.assertEqual((await track.recv()).width, 120)
        track.stop()

    async def test_nv12_conversion_with_non_aligned_stride(self) -> None:
        # 642x360 has padded line_size=656 in PyAV NV12.
        nv12 = make_nv12(642, 360, y_val=123, u_val=90, v_val=200)
        frame = nv12_bytes_to_video_frame(nv12, 642, 360)
        self.assertEqual((frame.width, frame.height), (642, 360))
        y_stride = frame.planes[0].line_size
        self.assertGreaterEqual(y_stride, 642)
        y_buf = bytes(frame.planes[0])
        # Verify first and last row visible pixels match exact Y value.
        self.assertEqual(y_buf[0], 123)
        self.assertEqual(y_buf[641], 123)
        self.assertEqual(y_buf[359 * y_stride + 641], 123)

    async def test_coalescing_dedup_generation_and_no_stale_replay(self) -> None:
        track = ScreenInputTrack(generation=3, min_interval=0.12)
        # Wrong generation rejected.
        self.assertFalse(track.push(make_nv12(160, 120, 10), 160, 120, generation=2))

        # First frame emitted immediately.
        self.assertTrue(track.push(make_nv12(160, 120, 40), 160, 120, generation=3))
        f1 = await asyncio.wait_for(track.recv(), timeout=1.0)
        self.assertEqual(bytes(f1.planes[0])[0], 40)

        # Identical frame deduplicated.
        self.assertFalse(track.push(make_nv12(160, 120, 40), 160, 120, generation=3))
        self.assertEqual(track.frames_deduplicated, 1)

        # Rapid burst of 3 distinct frames coalesces to latest (200) after pacing interval.
        track.push(make_nv12(160, 120, 80), 160, 120, generation=3)
        track.push(make_nv12(160, 120, 140), 160, 120, generation=3)
        track.push(make_nv12(160, 120, 200), 160, 120, generation=3)
        self.assertEqual(track.frames_dropped, 2)

        t0 = time.monotonic()
        f2 = await asyncio.wait_for(track.recv(), timeout=1.0)
        elapsed = time.monotonic() - t0
        self.assertGreaterEqual(elapsed, 0.08)
        self.assertEqual(bytes(f2.planes[0])[0], 200)
        self.assertGreater(f2.pts, f1.pts)

        # No stale replay: recv must wait indefinitely when no new frame arrives,
        # and stop() must wake it immediately with MediaStreamError.
        recv_task = asyncio.create_task(track.recv())
        await asyncio.sleep(0.18)
        self.assertFalse(recv_task.done())
        track.stop()
        with self.assertRaises(MediaStreamError):
            await asyncio.wait_for(recv_task, timeout=0.5)
        await asyncio.wait_for(track.wait_stopped_idle(), timeout=0.5)


class _SubprocessClient:
    """Async stdin/stdout frame client for testing the real bridge.py process."""

    def __init__(self, proc: asyncio.subprocess.Process) -> None:
        self.proc = proc

    async def send(self, kind: FrameKind, payload: bytes = b"") -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(encode_frame(kind, payload))
        await self.proc.stdin.drain()

    async def recv(self, timeout: float = 5.0) -> tuple[FrameKind, bytes]:
        assert self.proc.stdout is not None
        header = await asyncio.wait_for(
            self.proc.stdout.readexactly(HEADER_SIZE), timeout=timeout
        )
        kind, length = parse_header(header, inbound_only=False)
        payload = b""
        if length > 0:
            payload = await asyncio.wait_for(
                self.proc.stdout.readexactly(length), timeout=timeout
            )
        return kind, payload


class _RemoteToneTrack(AudioStreamTrack):
    def __init__(self) -> None:
        super().__init__()
        self._pts = 0
        self._tone = make_sine_pcm24k(AUDIO_FRAME_SAMPLES, freq_hz=660.0, amp=10000)

    async def recv(self) -> av.AudioFrame:
        await asyncio.sleep(0.02)
        frame = av.AudioFrame(format="s16", layout="mono", samples=AUDIO_FRAME_SAMPLES)
        frame.planes[0].update(self._tone)
        frame.pts = self._pts
        frame.sample_rate = AUDIO_RATE
        frame.time_base = Fraction(1, AUDIO_RATE)
        self._pts += AUDIO_FRAME_SAMPLES
        return frame


class TestBridgeSubprocessLoopback(unittest.IsolatedAsyncioTestCase):
    async def _spawn_bridge(
        self,
    ) -> tuple[asyncio.subprocess.Process, _SubprocessClient]:
        sanitized_env = {
            "PATH": "/usr/bin:/bin",
            "LANG": "C.UTF-8",
            "LC_ALL": "C.UTF-8",
            "PYTHONDONTWRITEBYTECODE": "1",
            "PYTHONNOUSERSITE": "1",
            "PYTHONUNBUFFERED": "1",
        }
        proc = await asyncio.create_subprocess_exec(
            sys.executable,
            "-s",
            "-E",
            "-B",
            "-u",
            str(TRANSPORT_DIR / "bridge.py"),
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            env=sanitized_env,
        )
        return proc, _SubprocessClient(proc)

    async def test_full_webrtc_loopback_media_gates_video_pause_resume_and_teardown(
        self,
    ) -> None:
        import aioice.ice

        orig_get_host_addresses = aioice.ice.get_host_addresses
        aioice.ice.get_host_addresses = lambda use_ipv4, use_ipv6: (
            ["127.0.0.1"] if use_ipv4 else ["::1"]
        )
        proc, client = await self._spawn_bridge()
        remote_pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        remote_tasks: list[asyncio.Task[None]] = []
        remote_events_rx: list[dict] = []
        remote_video_lumas: list[int] = []
        remote_audio_nonzero = 0
        remote_dc_open = asyncio.Event()
        remote_dc_holder: list[object] = []

        @remote_pc.on("datachannel")
        def on_dc(ch) -> None:
            remote_dc_holder.append(ch)
            if ch.readyState == "open":
                remote_dc_open.set()

            @ch.on("open")
            def _open() -> None:
                remote_dc_open.set()

            @ch.on("message")
            def _msg(msg) -> None:
                obj = json.loads(msg if isinstance(msg, str) else msg.decode("utf-8"))
                remote_events_rx.append(obj)
                if obj.get("type") == "session.close":
                    ch.send(json.dumps({"type": "session.closed"}))
                else:
                    ch.send(json.dumps({"type": "server.echo", "id": obj.get("id")}))

        @remote_pc.on("track")
        def on_track(track) -> None:
            async def pump() -> None:
                nonlocal remote_audio_nonzero
                resampler = (
                    av.AudioResampler(format="s16", layout="mono", rate=AUDIO_RATE)
                    if track.kind == "audio"
                    else None
                )
                try:
                    while True:
                        frame = await track.recv()
                        if track.kind == "video":
                            remote_video_lumas.append(int(bytes(frame.planes[0])[0]))
                        elif resampler is not None:
                            for rf in resampler.resample(frame):
                                pcm = bytes(rf.planes[0])[: rf.samples * 2]
                                if any(
                                    abs(s) > 400
                                    for (s,) in struct.iter_unpack("<h", pcm)
                                ):
                                    remote_audio_nonzero += 1
                except MediaStreamError:
                    return

            remote_tasks.append(asyncio.create_task(pump()))

        remote_pc.addTrack(_RemoteToneTrack())

        received_events: list[dict] = []
        received_audio_bytes = 0
        received_pongs: list[int] = []
        received_failures: list[str] = []

        async def reader_loop() -> None:
            nonlocal received_audio_bytes
            try:
                while True:
                    kind, payload = await client.recv(timeout=10.0)
                    if kind == FrameKind.REMOTE_EVENT:
                        received_events.append(json.loads(payload.decode("utf-8")))
                    elif kind == FrameKind.REMOTE_AUDIO:
                        received_audio_bytes += len(payload)
                    elif kind == FrameKind.PONG:
                        received_pongs.append(struct.unpack("!I", payload)[0])
                    elif kind == FrameKind.FAILURE:
                        received_failures.append(payload.decode("utf-8"))
            except (TimeoutError, asyncio.IncompleteReadError, asyncio.CancelledError):
                return

        reader_task: asyncio.Task[None] | None = None
        try:
            # 1. Request SDP offer (using loopback_only and faster video interval for deterministic tests).
            await client.send(
                FrameKind.OFFER,
                json.dumps({"video_min_interval": 0.1, "loopback_only": True}).encode(
                    "utf-8"
                ),
            )
            kind, sdp_bytes = await client.recv(timeout=5.0)
            self.assertEqual(kind, FrameKind.OFFER_SDP)
            offer_sdp = sdp_bytes.decode("utf-8")
            self.assertIn("m=audio", offer_sdp)
            self.assertIn("m=video", offer_sdp)
            self.assertIn("a=sendonly", offer_sdp)
            self.assertIn("H264", offer_sdp)

            # 2. Local answering peer generates real SDP answer.
            await remote_pc.setRemoteDescription(
                RTCSessionDescription(sdp=offer_sdp, type="offer")
            )
            await remote_pc.setLocalDescription(await remote_pc.createAnswer())
            await client.send(
                FrameKind.ANSWER,
                remote_pc.localDescription.sdp.encode("utf-8"),
            )

            reader_task = asyncio.create_task(reader_loop())
            await asyncio.wait_for(remote_dc_open.wait(), timeout=5.0)

            # 3. Heartbeat ping/pong.
            await client.send(FrameKind.PING, struct.pack("!I", 77))
            await asyncio.sleep(0.2)
            self.assertIn(77, received_pongs)

            # 4. Verify starts gated off: send audio + video while gated off -> nothing crosses!
            await client.send(
                FrameKind.AUDIO, make_sine_pcm24k(960, freq_hz=440.0, amp=12000)
            )
            await client.send(
                FrameKind.VIDEO_NV12,
                encode_video_nv12(320, 240, 0, make_nv12(320, 240, 180)),
            )
            await asyncio.sleep(0.35)
            self.assertEqual(remote_audio_nonzero, 0)
            self.assertEqual(remote_video_lumas, [])
            self.assertEqual(received_audio_bytes, 0)

            # 5. Open all gates (generation 1).
            await client.send(
                FrameKind.MEDIA_GATE, encode_media_gate(True, True, True, 1)
            )

            # 5a. Data channel event round-trip.
            await client.send(
                FrameKind.EVENT,
                json.dumps({"type": "ping", "id": "ev-1"}).encode("utf-8"),
            )

            # 5b. Outbound 24kHz arbitrary audio chunks + inbound 24kHz playback.
            tone_chunk = make_sine_pcm24k(300, freq_hz=500.0, amp=12000)
            for _ in range(12):
                await client.send(FrameKind.AUDIO, tone_chunk)
                await asyncio.sleep(0.015)

            # 5c. Outbound NV12 H264 video frame 1 (dark, Y=40).
            await client.send(
                FrameKind.VIDEO_NV12,
                encode_video_nv12(320, 240, 1, make_nv12(320, 240, 40)),
            )
            await asyncio.sleep(0.4)

            self.assertTrue(any(e.get("id") == "ev-1" for e in received_events))
            self.assertGreater(remote_audio_nonzero, 0)
            self.assertGreater(received_audio_bytes, 0)
            self.assertEqual(received_audio_bytes % 2, 0)
            self.assertGreaterEqual(len(remote_video_lumas), 1)
            self.assertLess(remote_video_lumas[0], 70)

            # 5d. Verify no stale video replay when no new frame is sent.
            count_before_idle = len(remote_video_lumas)
            await asyncio.sleep(0.3)
            self.assertEqual(len(remote_video_lumas), count_before_idle)

            # 6. Pause video & playback (generation 2): sender detached, playback muted.
            await client.send(
                FrameKind.MEDIA_GATE, encode_media_gate(True, False, False, 2)
            )
            await asyncio.sleep(0.15)
            audio_after_mute = received_audio_bytes
            video_after_pause = len(remote_video_lumas)

            # Pushing NV12 while video paused must be ignored.
            await client.send(
                FrameKind.VIDEO_NV12,
                encode_video_nv12(320, 240, 2, make_nv12(320, 240, 120)),
            )
            await asyncio.sleep(0.25)
            self.assertEqual(len(remote_video_lumas), video_after_pause)
            self.assertEqual(received_audio_bytes, audio_after_mute)

            # 7. Resume video (generation 3): fresh track reattached without renegotiation!
            await client.send(
                FrameKind.MEDIA_GATE, encode_media_gate(False, True, False, 3)
            )
            await asyncio.sleep(0.05)
            await client.send(
                FrameKind.VIDEO_NV12,
                encode_video_nv12(320, 240, 3, make_nv12(320, 240, 210)),
            )
            await asyncio.sleep(0.45)
            self.assertGreater(len(remote_video_lumas), video_after_pause)
            self.assertGreater(remote_video_lumas[-1], 180)

            # No scheduling delays between detaching and replacing the sender.
            for generation in range(4, 24, 2):
                await client.send(
                    FrameKind.MEDIA_GATE,
                    encode_media_gate(False, False, False, generation),
                )
                await client.send(
                    FrameKind.MEDIA_GATE,
                    encode_media_gate(False, True, False, generation + 1),
                )
            await client.send(
                FrameKind.VIDEO_NV12,
                encode_video_nv12(320, 240, 23, make_nv12(320, 240, 75)),
            )
            for _ in range(50):
                if remote_video_lumas[-1] < 110:
                    break
                await asyncio.sleep(0.02)
            self.assertLess(remote_video_lumas[-1], 110)

            # 8. Graceful session.close event + EOF teardown.
            await client.send(
                FrameKind.MEDIA_GATE, encode_media_gate(False, False, False, 24)
            )
            await client.send(
                FrameKind.EVENT, json.dumps({"type": "session.close"}).encode("utf-8")
            )
            await asyncio.sleep(0.25)
            self.assertTrue(
                any(e.get("type") == "session.closed" for e in received_events)
            )
            self.assertEqual(received_failures, [])

            # Close stdin -> bridge must exit cleanly on EOF.
            assert proc.stdin is not None
            proc.stdin.close()
            rc = await asyncio.wait_for(proc.wait(), timeout=3.0)
            self.assertEqual(rc, 0)
        finally:
            if reader_task is not None:
                reader_task.cancel()
                await asyncio.gather(reader_task, return_exceptions=True)
            for t in remote_tasks:
                t.cancel()
            await asyncio.gather(*remote_tasks, return_exceptions=True)
            await remote_pc.close()
            if proc.returncode is None:
                proc.kill()
                await proc.wait()
            aioice.ice.get_host_addresses = orig_get_host_addresses

    async def test_fault_invalid_protocol_header_and_bad_sdp(self) -> None:
        # Case A: invalid protocol version triggers sanitized FAILURE + clean exit.
        proc1, client1 = await self._spawn_bridge()
        try:
            assert proc1.stdin is not None
            proc1.stdin.write(HEADER_STRUCT.pack(7, FrameKind.OFFER, 0, 0))
            await proc1.stdin.drain()
            kind, payload = await client1.recv(timeout=3.0)
            self.assertEqual(kind, FrameKind.FAILURE)
            self.assertIn("protocol version", payload.decode("utf-8").lower())
            rc = await asyncio.wait_for(proc1.wait(), timeout=3.0)
            self.assertEqual(rc, 0)
        finally:
            if proc1.returncode is None:
                proc1.kill()
                await proc1.wait()

        # Case B: malformed SDP answer triggers sanitized FAILURE + clean exit.
        proc2, client2 = await self._spawn_bridge()
        try:
            await client2.send(FrameKind.OFFER)
            kind, _ = await client2.recv(timeout=5.0)
            self.assertEqual(kind, FrameKind.OFFER_SDP)
            await client2.send(FrameKind.ANSWER, b"not a valid sdp answer")
            kind2, payload2 = await client2.recv(timeout=3.0)
            self.assertEqual(kind2, FrameKind.FAILURE)
            self.assertIn("sdp", payload2.decode("utf-8").lower())
            rc2 = await asyncio.wait_for(proc2.wait(), timeout=3.0)
            self.assertEqual(rc2, 0)
        finally:
            if proc2.returncode is None:
                proc2.kill()
                await proc2.wait()


if __name__ == "__main__":
    unittest.main()
