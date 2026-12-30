#!/usr/bin/env python3
"""Permission-free local mock OpenAI service + answering aiortc peer bound to loopback.

Used by Swift LoopbackTests for deterministic end-to-end testing of Sightline:
- HTTP/1.1 API server bound strictly to 127.0.0.1 on an ephemeral port (0):
  - POST /v1/live/sessions         (SDP offer validation, answering aiortc peer)
  - POST /v1/audio/transcriptions  (multipart WAV 24kHz mono PCM16LE validation)
  - POST /v1/responses             (optional dictation cleanup response)
  - GET  /_test/state              (inspect observed requests, events, audio, video)
  - POST /_test/emit               (send JSON event(s) over active oai-events DC)
  - POST /_test/reset_audio_counter (zero recent non-zero audio counter)
  - POST /_test/shutdown           (graceful stop)
- Separate answering RTCPeerConnection constrained strictly to loopback ICE candidates.
- Zero external network calls, zero shell execution, zero disk logging, auto-exit on
  parent death or stdin EOF.
"""

from __future__ import annotations

import argparse
import asyncio
import email.parser
import email.policy
import io
import ipaddress
import json
import logging
import math
import os
import signal
import struct
import sys
import wave
from contextlib import suppress
from fractions import Fraction
from typing import Any

import aioice.ice
import av
from aiortc import (
    AudioStreamTrack,
    RTCConfiguration,
    RTCPeerConnection,
    RTCSessionDescription,
)
from aiortc.mediastreams import MediaStreamError

AUDIO_RATE = 24_000
AUDIO_FRAME_SAMPLES = 480  # 20ms @ 24kHz
PARENT_WATCHDOG_INTERVAL = 1.0
MAX_HTTP_BODY_BYTES = 16 * 1024 * 1024


def _constrain_loopback_ice() -> None:
    """Restrict all aioice host candidate gathering strictly to loopback."""
    aioice.ice.get_host_addresses = lambda use_ipv4, use_ipv6: (
        ["127.0.0.1"] if use_ipv4 else ["::1"]
    )


def extract_ice_candidates(sdp: str) -> list[str]:
    """Return candidate IP addresses from all `a=candidate:` lines in an SDP."""
    ips: list[str] = []
    for raw_line in sdp.splitlines():
        line = raw_line.strip()
        if not line.startswith("a=candidate:"):
            continue
        parts = line.split()
        if len(parts) >= 5:
            ips.append(parts[4])
    return ips


def validate_loopback_sdp(sdp: str, label: str) -> list[str]:
    """Ensure every ICE candidate and media connection address in the SDP is loopback."""
    ips = extract_ice_candidates(sdp)
    if not ips:
        raise ValueError(f"{label} SDP contains no ICE candidates")
    for ip_str in ips:
        addr = ipaddress.ip_address(ip_str)
        if not addr.is_loopback:
            raise ValueError(
                f"{label} SDP contains non-loopback ICE candidate: {ip_str}"
            )
    for raw_line in sdp.splitlines():
        line = raw_line.strip()
        if line.startswith("c=IN "):
            parts = line.split()
            if len(parts) >= 3:
                conn_ip = parts[2].split("/", 1)[0]
                addr = ipaddress.ip_address(conn_ip)
                if not (addr.is_loopback or addr.is_unspecified):
                    raise ValueError(
                        f"{label} SDP contains non-loopback connection address: {conn_ip}"
                    )
    return ips


def _make_sine_pcm24k(samples: int, freq_hz: float = 660.0, amp: int = 9000) -> bytes:
    buf = bytearray(samples * 2)
    for i in range(samples):
        sample = int(amp * math.sin(2.0 * math.pi * freq_hz * i / AUDIO_RATE))
        struct.pack_into("<h", buf, i * 2, sample)
    return bytes(buf)


class _RemoteToneTrack(AudioStreamTrack):
    """Deterministic 24kHz mono sine-wave track sent from answering peer to Sightline."""

    def __init__(self) -> None:
        super().__init__()
        self._pts = 0
        self.audible = True
        self._pcm = _make_sine_pcm24k(AUDIO_FRAME_SAMPLES, freq_hz=660.0, amp=9000)

    async def recv(self) -> av.AudioFrame:
        await asyncio.sleep(0.02)
        frame = av.AudioFrame(format="s16", layout="mono", samples=AUDIO_FRAME_SAMPLES)
        frame.planes[0].update(self._pcm if self.audible else bytes(len(self._pcm)))
        frame.pts = self._pts
        frame.sample_rate = AUDIO_RATE
        frame.time_base = Fraction(1, AUDIO_RATE)
        self._pts += AUDIO_FRAME_SAMPLES
        return frame


class _AnsweringSession:
    """Single WebRTC answering peer handling audio, H.264 video, and oai-events DC."""

    def __init__(
        self,
        session_id: str,
        *,
        wait_for_input: bool = False,
        final_seconds: int = 60,
        final_video_seconds: int = 30,
    ) -> None:
        self.session_id = session_id
        self.final_seconds = final_seconds
        self.final_video_seconds = final_video_seconds
        self.pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self.dc: Any = None
        self.dc_open = False
        self.connection_state = "new"
        self.received_events: list[dict[str, Any]] = []
        self.sent_events: list[dict[str, Any]] = []
        self.audio_frames_total = 0
        self.audio_frames_nonzero = 0
        self.audio_nonzero_since_reset = 0
        self.video_frames: list[dict[str, Any]] = []
        self._tasks: list[asyncio.Task[None]] = []
        self._closed = False
        self._followup_seq = 0

        self._speaker = _RemoteToneTrack()
        self._speaker.audible = not wait_for_input
        self.pc.addTrack(self._speaker)

        @self.pc.on("connectionstatechange")
        def _on_conn_state() -> None:
            self.connection_state = self.pc.connectionState

        @self.pc.on("datachannel")
        def _on_dc(channel: Any) -> None:
            self.dc = channel

            def _mark_open() -> None:
                if self.dc_open:
                    return
                self.dc_open = True
                # Send session.started immediately over the real oai-events channel.
                self.send_event({"type": "session.started"})

            if channel.readyState == "open":
                _mark_open()

            @channel.on("open")
            def _on_open() -> None:
                _mark_open()

            @channel.on("message")
            def _on_message(msg: object) -> None:
                text = (
                    msg
                    if isinstance(msg, str)
                    else bytes(msg).decode("utf-8", errors="replace")
                )
                try:
                    obj = json.loads(text)
                except json.JSONDecodeError:
                    obj = {"raw": text}
                if isinstance(obj, dict):
                    self.received_events.append(obj)
                    self._handle_client_event(obj)

        @self.pc.on("track")
        def _on_track(track: Any) -> None:
            self._tasks.append(asyncio.create_task(self._consume_track(track)))

    def _handle_client_event(self, event: dict[str, Any]) -> None:
        kind = event.get("type")
        if kind == "session.close":
            self.send_event(
                {
                    "type": "session.closed",
                    "usage": {
                        "seconds": self.final_seconds,
                        "video_seconds": self.final_video_seconds,
                    },
                }
            )
        elif kind == "response.create":
            self._followup_seq += 1
            resp_id = f"resp_followup_{self._followup_seq}"
            self.send_event(
                {
                    "type": "response.event",
                    "delegation_id": f"deleg_followup_{self._followup_seq}",
                    "event": {
                        "type": "response.completed",
                        "response": {
                            "id": resp_id,
                            "status": "completed",
                            "usage": {
                                "input_tokens": 500,
                                "output_tokens": 100,
                            },
                        },
                    },
                }
            )
            self.send_event(
                {
                    "type": "session.output_transcript.delta",
                    "delta": " T3 action recorded.",
                }
            )

    def send_event(self, event: dict[str, Any]) -> bool:
        if self.dc is None or self.dc.readyState != "open":
            return False
        self.dc.send(json.dumps(event, separators=(",", ":")))
        self.sent_events.append(event)
        return True

    async def answer_offer(self, offer_sdp: str) -> str:
        await self.pc.setRemoteDescription(
            RTCSessionDescription(sdp=offer_sdp, type="offer")
        )
        answer = await self.pc.createAnswer()
        await self.pc.setLocalDescription(answer)
        return self.pc.localDescription.sdp

    async def _consume_track(self, track: Any) -> None:
        resampler = (
            av.AudioResampler(format="s16", layout="mono", rate=AUDIO_RATE)
            if track.kind == "audio"
            else None
        )
        try:
            while not self._closed:
                frame = await track.recv()
                if track.kind == "video":
                    y_plane = frame.planes[0]
                    y_stride = y_plane.line_size
                    raw_y = bytes(y_plane)
                    w = frame.width
                    h = frame.height
                    # Sample every 8th row/column for fast, accurate mean luma.
                    acc = 0
                    count = 0
                    for row in range(0, h, max(1, h // 16)):
                        base = row * y_stride
                        for col in range(0, w, max(1, w // 16)):
                            acc += raw_y[base + col]
                            count += 1
                    mean_y = round(acc / max(1, count), 2)
                    self.video_frames.append(
                        {"width": w, "height": h, "mean_y": mean_y}
                    )
                elif resampler is not None:
                    for resampled in resampler.resample(frame):
                        pcm = bytes(resampled.planes[0])[: resampled.samples * 2]
                        self.audio_frames_total += 1
                        if any(abs(s) > 450 for (s,) in struct.iter_unpack("<h", pcm)):
                            self.audio_frames_nonzero += 1
                            self.audio_nonzero_since_reset += 1
                            if (
                                self.audio_frames_nonzero == 8
                                and not self._speaker.audible
                            ):
                                self._tasks.append(
                                    asyncio.create_task(self._answer_input())
                                )
        except asyncio.CancelledError:
            return
        except MediaStreamError:
            return

    async def _answer_input(self) -> None:
        """Only decoded microphone audio can trigger this simulated first turn."""
        self.send_event({"type": "session.resumed"})
        self.send_event(
            {"type": "session.input_transcript.delta", "delta": "What is a creek?"}
        )
        envelope = {"type": "response.event", "delegation_id": "d1"}
        self.send_event(
            {
                "type": "session.delegation.created",
                "delegation": {"id": "d1", "target": "responses", "response_id": "r1"},
            }
        )
        self.send_event(
            {
                **envelope,
                "event": {"type": "response.created", "response": {"id": "r1"}},
            }
        )
        await asyncio.sleep(0.45)
        self.send_event(
            {
                **envelope,
                "event": {
                    "type": "response.completed",
                    "response": {
                        "id": "r1",
                        "status": "completed",
                        "usage": {"input_tokens": 1000, "output_tokens": 200},
                    },
                },
            }
        )
        self.send_event(
            {"type": "session.output_transcript.delta", "delta": "A small stream."}
        )
        self._speaker.audible = True

    def snapshot(self) -> dict[str, Any]:
        return {
            "session_id": self.session_id,
            "dc_open": self.dc_open,
            "connection_state": self.connection_state,
            "received_events": list(self.received_events),
            "sent_events": list(self.sent_events),
            "audio_frames_total": self.audio_frames_total,
            "audio_frames_nonzero": self.audio_frames_nonzero,
            "audio_nonzero_since_reset": self.audio_nonzero_since_reset,
            "video_frames": list(self.video_frames),
        }

    async def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        for task in self._tasks:
            task.cancel()
        if self._tasks:
            await asyncio.gather(*self._tasks, return_exceptions=True)
        self._tasks.clear()
        try:
            await asyncio.wait_for(self.pc.close(), timeout=2.0)
        except (OSError, TimeoutError):
            return


def _parse_multipart(
    content_type: str, body: bytes
) -> tuple[dict[str, list[str]], bytes | None]:
    """Parse multipart/form-data fields and binary file part using Python stdlib."""
    raw = (
        f"Content-Type: {content_type}\r\nMIME-Version: 1.0\r\n\r\n".encode("latin-1")
        + body
    )
    msg = email.parser.BytesParser(policy=email.policy.default).parsebytes(raw)
    fields: dict[str, list[str]] = {}
    file_bytes: bytes | None = None
    if not msg.is_multipart():
        raise ValueError("Expected multipart/form-data payload")
    for part in msg.iter_parts():
        name = part.get_param("name", header="content-disposition")
        if not name:
            continue
        payload = part.get_payload(decode=True) or b""
        if name == "file":
            file_bytes = payload
        else:
            fields.setdefault(name, []).append(
                payload.decode("utf-8", errors="replace")
            )
    return fields, file_bytes


class MockOpenAIServer:
    """Loopback-only HTTP/1.1 mock OpenAI server owning answering aiortc sessions."""

    def __init__(
        self,
        *,
        api_key: str,
        transcript_text: str,
        wait_for_input: bool = False,
        reject_live: str | None = None,
    ) -> None:
        self.wait_for_input = wait_for_input
        self.reject_live = reject_live
        self.rejections = 0
        self.api_key = api_key
        self.transcript_text = transcript_text
        self.shutdown_event = asyncio.Event()
        self.live_requests: list[dict[str, Any]] = []
        self.transcriptions: list[dict[str, Any]] = []
        self.responses_requests: list[dict[str, Any]] = []
        self.sessions: list[_AnsweringSession] = []
        self._session_counter = 0

    @property
    def active_session(self) -> _AnsweringSession | None:
        return self.sessions[-1] if self.sessions else None

    async def close_all(self) -> None:
        for sess in self.sessions:
            await sess.close()
        self.sessions.clear()

    def _authorized(self, headers: dict[str, str]) -> bool:
        return headers.get("authorization") == f"Bearer {self.api_key}"

    async def handle_request(
        self, method: str, path: str, headers: dict[str, str], body: bytes
    ) -> tuple[int, dict[str, Any]]:
        if path.startswith("/v1/") and not self._authorized(headers):
            return 401, {"error": {"message": "Invalid API key"}}

        if method == "POST" and path == "/v1/live/sessions":
            return await self._handle_live_session(body)
        if method == "POST" and path == "/v1/audio/transcriptions":
            return self._handle_transcription(headers, body)
        if method == "POST" and path == "/v1/responses":
            return self._handle_responses(body)
        if method == "GET" and path == "/_test/state":
            return 200, self._state_snapshot()
        if method == "POST" and path == "/_test/emit":
            return self._handle_emit(body)
        if method == "POST" and path == "/_test/reset_audio_counter":
            if self.active_session is not None:
                self.active_session.audio_nonzero_since_reset = 0
            return 200, {"ok": True}
        if method == "POST" and path == "/_test/shutdown":
            self.shutdown_event.set()
            return 200, {"ok": True}
        return 404, {"error": {"message": f"Unknown route: {method} {path}"}}

    async def _handle_live_session(self, body: bytes) -> tuple[int, dict[str, Any]]:
        try:
            req = json.loads(body.decode("utf-8"))
        except ValueError:
            return 400, {"error": {"message": "Invalid JSON body"}}

        session_cfg = req.get("session") or {}
        transport = req.get("transport") or {}
        if transport.get("type") != "webrtc" or not isinstance(
            transport.get("sdp"), str
        ):
            return 400, {"error": {"message": "Missing WebRTC SDP offer"}}

        offer_sdp = transport["sdp"]
        try:
            offer_candidates = validate_loopback_sdp(offer_sdp, "offer")
        except ValueError as exc:
            return 400, {"error": {"message": str(exc)}}

        delegation = session_cfg.get("delegation") or {}
        backend = delegation.get("responses") or {}
        if self.reject_live and self.rejections == 0:
            if (
                session_cfg.get("model") != "gpt-live-1.2"
                or backend.get("model") != "gpt-6.2-sol"
                or not backend.get("tools")
                or backend.get("parallel_tool_calls") is not False
                or session_cfg.get("store") is not False
                or delegation.get("acknowledgement_delay_ms") != 400
            ):
                return 422, {"error": {"message": "Missing initial Sol configuration"}}
            self.rejections += 1
            code, param = {
                "timing": (
                    "unknown_parameter",
                    "session.delegation.acknowledgement_delay_ms",
                ),
                "tools": (
                    "invalid_function_parameters",
                    "session.delegation.responses.tools[0].parameters",
                ),
                "unknown": ("unrecognized_error", "unexpected-private-field"),
            }[self.reject_live]
            return 400, {
                "error": {
                    "code": code,
                    "param": param,
                    "message": "sensitive-provider-content",
                }
            }
        if self.reject_live == "timing" and "acknowledgement_delay_ms" in delegation:
            return 400, {"error": {"message": "Unchanged offer"}}
        if self.reject_live == "tools" and any(
            field in backend
            for field in ("tools", "tool_choice", "parallel_tool_calls")
        ):
            return 400, {"error": {"message": "Expected tool-free offer"}}

        self._session_counter += 1
        sess = _AnsweringSession(
            f"sess_loopback_{self._session_counter}", wait_for_input=self.wait_for_input
        )
        self.sessions.append(sess)

        try:
            answer_sdp = await sess.answer_offer(offer_sdp)
            answer_candidates = validate_loopback_sdp(answer_sdp, "answer")
        except (ValueError, RuntimeError, AssertionError) as exc:
            await sess.close()
            return 500, {
                "error": {
                    "message": f"Answer creation failed: {type(exc).__name__}: {exc}"
                }
            }

        tools = [
            t.get("name") for t in (backend.get("tools") or []) if isinstance(t, dict)
        ]

        self.live_requests.append(
            {
                "session_id": sess.session_id,
                "model": session_cfg.get("model"),
                "store": session_cfg.get("store"),
                "wake_policy": session_cfg.get("wake_policy"),
                "idle_timeout_s": session_cfg.get("idle_timeout_s"),
                "router_model": backend.get("model"),
                "tools": tools,
                "offer_has_audio": "m=audio" in offer_sdp,
                "offer_has_video": "m=video" in offer_sdp,
                "offer_has_sendonly": "a=sendonly" in offer_sdp,
                "offer_has_h264": "H264" in offer_sdp,
                "offer_candidates": offer_candidates,
                "answer_candidates": answer_candidates,
            }
        )

        return 201, {
            "session": {"id": sess.session_id},
            "transport": {
                "type": "webrtc",
                "sdp": answer_sdp,
            },
        }

    def _handle_transcription(
        self, headers: dict[str, str], body: bytes
    ) -> tuple[int, dict[str, Any]]:
        content_type = headers.get("content-type", "")
        try:
            fields, wav_bytes = _parse_multipart(content_type, body)
        except (ValueError, TypeError, KeyError) as exc:
            return 400, {"error": {"message": f"Invalid multipart payload: {exc}"}}
        if not wav_bytes:
            return 400, {"error": {"message": "Missing audio file"}}

        try:
            with wave.open(io.BytesIO(wav_bytes), "rb") as wf:
                channels = wf.getnchannels()
                sampwidth = wf.getsampwidth()
                framerate = wf.getframerate()
                nframes = wf.getnframes()
                pcm = wf.readframes(nframes)
        except (wave.Error, ValueError, EOFError) as exc:
            return 400, {"error": {"message": f"Invalid WAV audio: {exc}"}}

        if channels != 1 or sampwidth != 2 or framerate != AUDIO_RATE or nframes < 2400:
            return 400, {"error": {"message": "Unexpected WAV format or duration"}}

        nonzero_samples = any(abs(s) > 100 for (s,) in struct.iter_unpack("<h", pcm))
        self.transcriptions.append(
            {
                "model": (fields.get("model") or [None])[0],
                "keywords": fields.get("keywords[]") or [],
                "wav_bytes": len(wav_bytes),
                "channels": channels,
                "sampwidth": sampwidth,
                "framerate": framerate,
                "nframes": nframes,
                "nonzero_samples": nonzero_samples,
            }
        )
        return 200, {
            "text": self.transcript_text,
            "languages": ["en"],
            "usage": {"type": "duration", "seconds": math.ceil(nframes / framerate)},
        }

    def _handle_responses(self, body: bytes) -> tuple[int, dict[str, Any]]:
        try:
            req = json.loads(body.decode("utf-8"))
        except ValueError:
            return 400, {"error": {"message": "Invalid JSON body"}}
        text_in = str(req.get("input") or "").strip()
        self.responses_requests.append(
            {
                "model": req.get("model"),
                "store": req.get("store"),
                "input": text_in,
            }
        )
        return 200, {
            "id": f"resp_polish_{len(self.responses_requests)}",
            "status": "completed",
            "output": [
                {
                    "type": "message",
                    "status": "completed",
                    "role": "assistant",
                    "content": [{"type": "output_text", "text": text_in}],
                }
            ],
            "usage": {"input_tokens": 40, "output_tokens": 10},
        }

    def _handle_emit(self, body: bytes) -> tuple[int, dict[str, Any]]:
        sess = self.active_session
        if sess is None or not sess.dc_open:
            return 409, {"error": {"message": "No open WebRTC data channel"}}
        try:
            payload = json.loads(body.decode("utf-8"))
        except ValueError:
            return 400, {"error": {"message": "Invalid JSON payload"}}
        events = payload if isinstance(payload, list) else [payload]
        sent = 0
        for ev in events:
            if isinstance(ev, dict) and sess.send_event(ev):
                sent += 1
        return 200, {"sent": sent}

    def _state_snapshot(self) -> dict[str, Any]:
        return {
            "rejections": self.rejections,
            "live_requests": list(self.live_requests),
            "transcriptions": list(self.transcriptions),
            "responses_requests": list(self.responses_requests),
            "session": self.active_session.snapshot() if self.active_session else None,
        }


async def _read_chunked_body(reader: asyncio.StreamReader) -> bytes:
    chunks = bytearray()
    while True:
        size_line = await reader.readline()
        if not size_line:
            break
        size_str = size_line.split(b";", 1)[0].strip()
        chunk_size = int(size_str, 16)
        if chunk_size == 0:
            # Consume trailing headers/CRLF.
            while True:
                trailer = await reader.readline()
                if not trailer or trailer in (b"\r\n", b"\n"):
                    break
            break
        if len(chunks) + chunk_size > MAX_HTTP_BODY_BYTES:
            raise ValueError("HTTP body exceeds limit")
        chunks.extend(await reader.readexactly(chunk_size))
        await reader.readexactly(2)  # CRLF
    return bytes(chunks)


async def _serve_connection(
    server: MockOpenAIServer,
    reader: asyncio.StreamReader,
    writer: asyncio.StreamWriter,
) -> None:
    try:
        request_line = await asyncio.wait_for(reader.readline(), timeout=15.0)
        if not request_line:
            return
        parts = request_line.decode("latin-1").strip().split()
        if len(parts) < 2:
            return
        method, raw_path = parts[0], parts[1]
        path = raw_path.split("?", 1)[0]

        headers: dict[str, str] = {}
        while True:
            line = await asyncio.wait_for(reader.readline(), timeout=15.0)
            if not line or line in (b"\r\n", b"\n"):
                break
            decoded = line.decode("latin-1").strip()
            if ":" in decoded:
                k, v = decoded.split(":", 1)
                headers[k.strip().lower()] = v.strip()

        if headers.get("expect", "").lower() == "100-continue":
            writer.write(b"HTTP/1.1 100 Continue\r\n\r\n")
            await writer.drain()

        if "chunked" in headers.get("transfer-encoding", "").lower():
            body = await asyncio.wait_for(_read_chunked_body(reader), timeout=30.0)
        else:
            content_length = int(headers.get("content-length", "0"))
            if content_length < 0 or content_length > MAX_HTTP_BODY_BYTES:
                raise ValueError("Invalid Content-Length")
            body = (
                await asyncio.wait_for(reader.readexactly(content_length), timeout=30.0)
                if content_length > 0
                else b""
            )

        status, payload = await server.handle_request(method, path, headers, body)
        encoded = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        reason = {
            200: "OK",
            201: "Created",
            400: "Bad Request",
            401: "Unauthorized",
            404: "Not Found",
            409: "Conflict",
            500: "Internal Server Error",
        }.get(status, "Error")
        response = (
            f"HTTP/1.1 {status} {reason}\r\n"
            f"Content-Type: application/json\r\n"
            f"Content-Length: {len(encoded)}\r\n"
            f"Connection: close\r\n\r\n"
        ).encode("latin-1") + encoded
        writer.write(response)
        await writer.drain()
    except Exception as exc:  # noqa: BLE001 - report mock server faults to the test client
        try:
            err = json.dumps(
                {"error": {"message": f"{type(exc).__name__}: {exc}"}}
            ).encode("utf-8")
            writer.write(
                (
                    f"HTTP/1.1 500 Internal Server Error\r\n"
                    f"Content-Type: application/json\r\n"
                    f"Content-Length: {len(err)}\r\n"
                    f"Connection: close\r\n\r\n"
                ).encode("latin-1")
                + err
            )
            await writer.drain()
        except OSError:
            return
    finally:
        with suppress(OSError):
            writer.close()
            await writer.wait_closed()


async def _parent_watchdog(initial_ppid: int, stop_event: asyncio.Event) -> None:
    while not stop_event.is_set():
        await asyncio.sleep(PARENT_WATCHDOG_INTERVAL)
        current = os.getppid()
        if current == 1 or current != initial_ppid:
            stop_event.set()
            return


async def _stdin_eof_watcher(stop_event: asyncio.Event) -> None:
    """Exit cleanly if the parent closes our stdin pipe."""
    loop = asyncio.get_running_loop()

    def _wait_eof() -> None:
        try:
            while True:
                data = os.read(0, 64)
                if not data:
                    return
        except OSError:
            return

    await loop.run_in_executor(None, _wait_eof)
    stop_event.set()


async def _run(args: argparse.Namespace) -> int:
    _constrain_loopback_ice()
    logging.disable(logging.CRITICAL)
    av.logging.set_level(av.logging.PANIC)

    mock = MockOpenAIServer(
        api_key=args.api_key,
        transcript_text=args.transcript,
        wait_for_input=args.wait_for_input,
        reject_live=args.reject_live,
    )
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            loop.add_signal_handler(sig, mock.shutdown_event.set)
        except NotImplementedError:
            pass

    tcp_server = await asyncio.start_server(
        lambda r, w: _serve_connection(mock, r, w),
        host="127.0.0.1",
        port=0,
    )
    sockets = tcp_server.sockets or []
    if not sockets:
        return 1
    host, port = sockets[0].getsockname()[:2]
    if host != "127.0.0.1":
        tcp_server.close()
        await tcp_server.wait_closed()
        return 1

    # Emit single readiness JSON line for the Swift test harness.
    sys.stdout.write(
        json.dumps({"host": host, "port": port}, separators=(",", ":")) + "\n"
    )
    sys.stdout.flush()

    watchdog = asyncio.create_task(_parent_watchdog(os.getppid(), mock.shutdown_event))
    stdin_watch = asyncio.create_task(_stdin_eof_watcher(mock.shutdown_event))
    try:
        await mock.shutdown_event.wait()
    finally:
        watchdog.cancel()
        stdin_watch.cancel()
        await asyncio.gather(watchdog, stdin_watch, return_exceptions=True)
        tcp_server.close()
        await tcp_server.wait_closed()
        await mock.close_all()
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Sightline loopback mock OpenAI Live server"
    )
    parser.add_argument("--api-key", default="sk-loopback-test-key")
    parser.add_argument("--wait-for-input", action="store_true")
    parser.add_argument("--reject-live", choices=["timing", "tools", "unknown"])
    parser.add_argument("--transcript", default="Check the trail map elevation units.")
    args = parser.parse_args()
    try:
        return asyncio.run(_run(args))
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
