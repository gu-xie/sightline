"""Bounded in-memory WebRTC media tracks for Sightline's private transport peer."""

from __future__ import annotations

import asyncio
import hashlib
import time
from fractions import Fraction

import av
from aiortc import AudioStreamTrack, VideoStreamTrack
from aiortc.mediastreams import MediaStreamError

AUDIO_RATE = 24000
AUDIO_FRAME_MS = 20
AUDIO_FRAME_SAMPLES = AUDIO_RATE * AUDIO_FRAME_MS // 1000  # 480 samples
AUDIO_FRAME_BYTES = AUDIO_FRAME_SAMPLES * 2  # 960 bytes (s16le mono)
AUDIO_MAX_BUFFER_BYTES = AUDIO_FRAME_BYTES * 40  # two 400 ms device callbacks
_SILENCE_BLOCK = bytes(AUDIO_FRAME_BYTES)

DEFAULT_VIDEO_MIN_INTERVAL = 1.0  # ~1 fps ceiling


class VoiceInputTrack(AudioStreamTrack):
    """Mono 24kHz PCM16LE audio track with bounded backlog and immediate gate purge.

    Starts gated off (emits silence) until explicitly enabled via set_enabled(True).
    Accepts arbitrary-length PCM16LE byte chunks without accumulating latency.
    """

    def __init__(self, *, max_buffer_bytes: int = AUDIO_MAX_BUFFER_BYTES) -> None:
        super().__init__()
        self._max_buffer_bytes = max(AUDIO_FRAME_BYTES, max_buffer_bytes & ~1)
        self._buf = bytearray()
        self._enabled = False
        self._stopped = False
        self._pts = 0
        self._deadline: float | None = None
        self.generation = 0
        self.dropped_bytes = 0

    @property
    def enabled(self) -> bool:
        return self._enabled

    @property
    def buffered_bytes(self) -> int:
        return len(self._buf)

    def set_enabled(self, enabled: bool) -> None:
        if self._enabled != enabled:
            self.generation += 1
        self._enabled = bool(enabled)
        if not self._enabled:
            self._buf.clear()

    def push(self, pcm: bytes) -> None:
        """Append mono 24kHz PCM16LE bytes; drop oldest samples if backlog exceeds cap."""
        if not self._enabled or self._stopped or not pcm:
            return
        usable = len(pcm) & ~1
        if usable <= 0:
            return
        self._buf.extend(pcm[:usable])
        overflow = len(self._buf) - self._max_buffer_bytes
        if overflow > 0:
            overflow = (overflow + 1) & ~1
            del self._buf[:overflow]
            self.dropped_bytes += overflow

    def stop(self) -> None:
        self._stopped = True
        self._enabled = False
        self._buf.clear()
        super().stop()

    def _pop_frame_bytes(self) -> bytes:
        if not self._enabled or not self._buf:
            return _SILENCE_BLOCK
        if len(self._buf) >= AUDIO_FRAME_BYTES:
            block = bytes(self._buf[:AUDIO_FRAME_BYTES])
            del self._buf[:AUDIO_FRAME_BYTES]
            return block
        # Play the remaining samples at their deadline, padding only the tail.
        block = bytes(self._buf).ljust(AUDIO_FRAME_BYTES, b"\0")
        self._buf.clear()
        return block

    async def recv(self) -> av.AudioFrame:
        if self._stopped or self.readyState != "live":
            raise MediaStreamError
        now = time.monotonic()
        step = AUDIO_FRAME_MS / 1000.0
        self._deadline = max(now - 0.1, (self._deadline or now) + step)
        wait = self._deadline - now
        if wait > 0:
            await asyncio.sleep(wait)
        if self._stopped or self.readyState != "live":
            raise MediaStreamError

        block = self._pop_frame_bytes()
        frame = av.AudioFrame(format="s16", layout="mono", samples=AUDIO_FRAME_SAMPLES)
        frame.planes[0].update(block)
        frame.pts = self._pts
        frame.sample_rate = AUDIO_RATE
        frame.time_base = Fraction(1, AUDIO_RATE)
        self._pts += AUDIO_FRAME_SAMPLES
        return frame


def nv12_bytes_to_video_frame(nv12: bytes, width: int, height: int) -> av.VideoFrame:
    """Build a PyAV NV12 VideoFrame from tightly packed Y+UV bytes, handling plane stride."""
    frame = av.VideoFrame(width, height, "nv12")
    y_size = width * height
    uv_height = height // 2
    view = memoryview(nv12)

    y_plane = frame.planes[0]
    y_stride = y_plane.line_size
    if y_stride == width:
        y_plane.update(view[:y_size])
    else:
        padded_y = bytearray(y_stride * height)
        for row in range(height):
            src_off = row * width
            dst_off = row * y_stride
            padded_y[dst_off : dst_off + width] = view[src_off : src_off + width]
        y_plane.update(padded_y)

    uv_plane = frame.planes[1]
    uv_stride = uv_plane.line_size
    if uv_stride == width:
        uv_plane.update(view[y_size:])
    else:
        padded_uv = bytearray(uv_stride * uv_height)
        for row in range(uv_height):
            src_off = y_size + row * width
            dst_off = row * uv_stride
            padded_uv[dst_off : dst_off + width] = view[src_off : src_off + width]
        uv_plane.update(padded_uv)

    return frame


class ScreenInputTrack(VideoStreamTrack):
    """Event-driven NV12 screen video track (~1 fps ceiling, on-change, zero stale replay).

    Holds at most one pending frame (latest wins). Stopping wakes recv() immediately and
    signals completion so RTCRtpSender.replaceTrack() never races with an old track.
    """

    def __init__(
        self,
        *,
        generation: int,
        min_interval: float = DEFAULT_VIDEO_MIN_INTERVAL,
    ) -> None:
        super().__init__()
        self.generation = generation
        self.min_interval = max(0.0, float(min_interval))
        self._start = time.monotonic()
        self._last_sent: float = 0.0
        self._last_pts: int = -1
        self._last_digest: bytes | None = None
        self._pending: tuple[bytes, int, int, bytes] | None = None
        self._wake = asyncio.Event()
        self._stopped = False
        self._in_recv = False
        self._recv_idle = asyncio.Event()
        self._recv_idle.set()
        self.frames_emitted = 0
        self.frames_dropped = 0
        self.frames_deduplicated = 0

    def push(self, nv12: bytes, width: int, height: int, generation: int) -> bool:
        """Accept a fresh NV12 frame for this generation; overwrite any unsent frame."""
        if self._stopped or generation != self.generation:
            return False
        digest = hashlib.blake2b(
            nv12, digest_size=16, person=width.to_bytes(4) + height.to_bytes(4)
        ).digest()
        if self._pending is None and digest == self._last_digest:
            self.frames_deduplicated += 1
            return False
        if self._pending is not None:
            self.frames_dropped += 1
        self._pending = (nv12, width, height, digest)
        self._wake.set()
        return True

    def stop(self) -> None:
        self._stopped = True
        self._pending = None
        self._wake.set()
        super().stop()

    async def wait_stopped_idle(self) -> None:
        """Wait until any active recv() call has exited after stop()."""
        await self._recv_idle.wait()

    async def _sleep_interruptible(self, delay: float) -> bool:
        """Sleep up to `delay` seconds, returning False immediately if stopped."""
        if delay <= 0:
            return not self._stopped
        if self._stopped:
            return False
        deadline = time.monotonic() + delay
        while not self._stopped:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return True
            self._wake.clear()
            if self._stopped:
                return False
            try:
                await asyncio.wait_for(self._wake.wait(), timeout=remaining)
            except TimeoutError:
                return not self._stopped
        return False

    async def recv(self) -> av.VideoFrame:
        self._in_recv = True
        self._recv_idle.clear()
        try:
            while True:
                if self._stopped or self.readyState != "live":
                    raise MediaStreamError

                if self._pending is None:
                    self._wake.clear()
                    if self._stopped or self.readyState != "live":
                        raise MediaStreamError
                    await self._wake.wait()
                    continue

                # Enforce ~1 fps ceiling while letting newer frames overwrite _pending.
                if self._last_sent > 0.0 and self.min_interval > 0.0:
                    wait = (self._last_sent + self.min_interval) - time.monotonic()
                    if wait > 0 and not await self._sleep_interruptible(wait):
                        raise MediaStreamError

                if self._stopped or self.readyState != "live":
                    raise MediaStreamError

                item = self._pending
                self._pending = None
                if item is None:
                    continue

                nv12, width, height, digest = item
                if digest == self._last_digest:
                    self.frames_deduplicated += 1
                    continue

                frame = await asyncio.to_thread(
                    nv12_bytes_to_video_frame, nv12, width, height
                )
                if self._stopped or self.readyState != "live":
                    raise MediaStreamError

                now = time.monotonic()
                pts = round((now - self._start) * 90000)
                if pts <= self._last_pts:
                    pts = self._last_pts + 1
                self._last_pts = pts
                self._last_sent = now
                self._last_digest = digest
                frame.pts = pts
                frame.time_base = Fraction(1, 90000)
                self.frames_emitted += 1
                return frame
        finally:
            self._in_recv = False
            self._recv_idle.set()
