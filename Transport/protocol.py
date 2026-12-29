"""Bounded binary wire protocol shared by Sightline's Swift and Python transport peers."""

from __future__ import annotations

import enum
import re
import struct

PROTOCOL_VERSION = 1

HEADER_STRUCT = struct.Struct("!BBHI")  # version, kind, flags, length
HEADER_SIZE = HEADER_STRUCT.size  # 8 bytes

MEDIA_GATE_STRUCT = struct.Struct("!BBBI")  # mic, video, playback, generation
VIDEO_NV12_STRUCT = struct.Struct("!III")  # width, height, generation
PING_STRUCT = struct.Struct("!I")  # sequence

MAX_CONTROL_BYTES = 256 * 1024  # 256 KiB
MAX_AUDIO_BYTES = 192 * 1024  # 192 KiB (~4s of 24kHz mono PCM16LE)
MAX_VIDEO_BYTES = 4 * 1024 * 1024  # 4 MiB (1080p NV12 is ~3.1 MiB)

MAX_VIDEO_WIDTH = 3840
MAX_VIDEO_HEIGHT = 2160


class FrameKind(enum.IntEnum):
    # Swift -> Python
    OFFER = 0x01
    ANSWER = 0x02
    MEDIA_GATE = 0x03
    EVENT = 0x04
    AUDIO = 0x05
    VIDEO_NV12 = 0x06
    PING = 0x07
    SHUTDOWN = 0x08

    # Python -> Swift
    OFFER_SDP = 0x81
    REMOTE_EVENT = 0x82
    REMOTE_AUDIO = 0x83
    FAILURE = 0x84
    PONG = 0x85
    STATE = 0x86


_VALID_INBOUND_KINDS = frozenset(
    {
        FrameKind.OFFER,
        FrameKind.ANSWER,
        FrameKind.MEDIA_GATE,
        FrameKind.EVENT,
        FrameKind.AUDIO,
        FrameKind.VIDEO_NV12,
        FrameKind.PING,
        FrameKind.SHUTDOWN,
    }
)

_VALID_ALL_KINDS = frozenset(int(k) for k in FrameKind)


class ProtocolError(ValueError):
    """Raised when a wire frame violates protocol version, kind, or size bounds."""


def max_payload_for_kind(kind: int) -> int:
    if kind in (FrameKind.AUDIO, FrameKind.REMOTE_AUDIO):
        return MAX_AUDIO_BYTES
    if kind == FrameKind.VIDEO_NV12:
        return MAX_VIDEO_BYTES
    if kind in _VALID_ALL_KINDS:
        return MAX_CONTROL_BYTES
    raise ProtocolError(f"Unknown frame kind: 0x{kind:02x}")


def encode_frame(kind: int, payload: bytes = b"") -> bytes:
    limit = max_payload_for_kind(kind)
    size = len(payload)
    if size > limit:
        raise ProtocolError(f"Outbound frame exceeds limit ({size} > {limit})")
    return HEADER_STRUCT.pack(PROTOCOL_VERSION, int(kind), 0, size) + payload


def parse_header(header: bytes, *, inbound_only: bool = True) -> tuple[FrameKind, int]:
    if len(header) != HEADER_SIZE:
        raise ProtocolError("Truncated frame header")
    version, raw_kind, _flags, length = HEADER_STRUCT.unpack(header)
    if version != PROTOCOL_VERSION:
        raise ProtocolError(f"Unsupported protocol version: {version}")
    allowed = _VALID_INBOUND_KINDS if inbound_only else _VALID_ALL_KINDS
    if raw_kind not in allowed:
        raise ProtocolError(f"Unsupported frame kind: 0x{raw_kind:02x}")
    kind = FrameKind(raw_kind)
    limit = max_payload_for_kind(kind)
    if length > limit:
        raise ProtocolError(f"Frame payload exceeds limit ({length} > {limit})")
    return kind, length


def encode_media_gate(mic: bool, video: bool, playback: bool, generation: int) -> bytes:
    return MEDIA_GATE_STRUCT.pack(
        1 if mic else 0,
        1 if video else 0,
        1 if playback else 0,
        generation & 0xFFFFFFFF,
    )


def decode_media_gate(payload: bytes) -> tuple[bool, bool, bool, int]:
    if len(payload) != MEDIA_GATE_STRUCT.size:
        raise ProtocolError("Invalid media gate payload size")
    mic, video, playback, generation = MEDIA_GATE_STRUCT.unpack(payload)
    return bool(mic), bool(video), bool(playback), generation


def encode_video_nv12(width: int, height: int, generation: int, nv12: bytes) -> bytes:
    expected = width * height * 3 // 2
    if width < 2 or height < 2 or (width & 1) or (height & 1):
        raise ProtocolError("Video dimensions must be positive even integers")
    if width > MAX_VIDEO_WIDTH or height > MAX_VIDEO_HEIGHT:
        raise ProtocolError("Video dimensions exceed limit")
    if len(nv12) != expected:
        raise ProtocolError("NV12 payload size mismatch")
    return VIDEO_NV12_STRUCT.pack(width, height, generation & 0xFFFFFFFF) + nv12


def decode_video_nv12(payload: bytes) -> tuple[int, int, int, memoryview]:
    if len(payload) < VIDEO_NV12_STRUCT.size:
        raise ProtocolError("Truncated video NV12 header")
    width, height, generation = VIDEO_NV12_STRUCT.unpack_from(payload, 0)
    if (
        width < 2
        or height < 2
        or (width & 1)
        or (height & 1)
        or width > MAX_VIDEO_WIDTH
        or height > MAX_VIDEO_HEIGHT
    ):
        raise ProtocolError("Invalid video dimensions")
    expected = width * height * 3 // 2
    body = memoryview(payload)[VIDEO_NV12_STRUCT.size :]
    if len(body) != expected:
        raise ProtocolError("NV12 payload size mismatch")
    return width, height, generation, body


_SECRET_PATTERNS = (
    re.compile(r"(?i)bearer\s+[A-Za-z0-9._~+/=-]{6,}"),
    re.compile(r"\bsk-[A-Za-z0-9_-]{8,}\b"),
    re.compile(r"(?i)(api[_-]?key|token|secret|authorization)\s*[:=]\s*\S+"),
)
_CTRL_PATTERN = re.compile(r"[\x00-\x1f\x7f]+")


def sanitize_error(message: str, *, limit: int = 240) -> str:
    """Return a single-line, bounded, secret-free diagnostic string."""
    text = str(message or "Transport error")
    for pattern in _SECRET_PATTERNS:
        text = pattern.sub("[redacted]", text)
    text = _CTRL_PATTERN.sub(" ", text).strip()
    if not text:
        text = "Transport error"
    if len(text) > limit:
        text = text[: limit - 1].rstrip() + "…"
    return text
