# Sightline WebRTC peer

`Sources/LiveTransport` manages an ephemeral Python subprocess that speaks WebRTC using pinned aiortc and PyAV. Swift owns the UI, device permissions, OpenAI HTTPS requests and T3 client. The peer receives no OpenAI API key, T3 authorization or inherited shell environment. It does handle sensitive media, SDP credentials and data channel events in memory.

## Boundaries

- Swift and the peer exchange length-prefixed bytes through inherited pipes. The peer duplicates the pipes onto private descriptors and redirects standard input and output. It opens WebRTC sockets, with no local HTTP or control listener. Tests use a separate loopback responder.
- All media gates start closed. Turning one off drops queued data and stops local delivery. The video sender detaches with `replaceTrack(None)`. A generation number prevents paused frames reappearing on a new track. Data already in the network or remote context cannot be recalled.
- Audio frames contain 24 kHz mono PCM16LE. Each outbound microphone queue holds at most 800 ms to accommodate two large Core Audio callbacks. The peer bounds its pipe playback queue to 100 ms. Slow consumers lose the oldest audio.
- The app supplies one selected window as tightly packed, even-sized NV12, up to 1280 × 720. The peer sends H.264, coalesces to the latest changed frame and normally samples at most once per second. Wire geometry and the 4 MiB limit are checked independently.
- Control frames take priority between packets. A parent watchdog, pipe EOF and heartbeats bound failures. Closing the bridge kills and reaps the peer. The controller requests a graceful Live close first when possible.
- `_guard_sender` wraps the pinned sender’s private `_next_encoded_frame` method per instance. It discards late encoded frames and handles an old track terminating after its replacement. Run the detachment and WebRTC loopback tests before upgrading aiortc.

## Swift API (`LiveTransport`)

```swift
@MainActor
public final class LiveBridge {
    public init(python: URL, script: URL)
    public var onEvent: ((Data) -> Void)?       // Raw UTF-8 JSON from oai-events
    public var onAudio: ((Data) -> Void)?       // 24 kHz mono PCM16LE playback
    public var onFailure: ((String) -> Void)?   // Sanitized single-line error

    public func offer() async throws -> String
    public func accept(answer: String) throws
    public func send(event: Data)
    public func send(audio: Data)
    public func send(nv12: Data, width: Int, height: Int)
    public func setMedia(mic: Bool, video: Bool, playback: Bool)
    public func close()
}
```

## Shutdown

1. `bridge.setMedia(mic: false, video: false, playback: false)`
2. `bridge.send(event: sessionCloseJSON)` and wait up to a bounded grace window for `session.closed`
3. `bridge.close()`

## Wire Protocol (`v1`)

8-byte big-endian header: `version: u8 (1)`, `kind: u8`, `flags: u16 (0)`, `length: u32`.

| Direction | Kind | Hex | Payload | Cap |
|---|---|---|---|---|
| Swift -> Python | `OFFER` | `0x01` | Empty (or optional JSON options) | 256 KiB |
| Swift -> Python | `ANSWER` | `0x02` | UTF-8 SDP answer | 256 KiB |
| Swift -> Python | `MEDIA_GATE` | `0x03` | `mic:u8, video:u8, playback:u8, gen:u32` | 256 KiB |
| Swift -> Python | `EVENT` | `0x04` | Raw UTF-8 JSON for `oai-events` | 256 KiB |
| Swift -> Python | `AUDIO` | `0x05` | Mono 24 kHz PCM16LE | 192 KiB |
| Swift -> Python | `VIDEO_NV12` | `0x06` | `w:u32, h:u32, gen:u32` + NV12 bytes | 4 MiB |
| Swift -> Python | `PING` | `0x07` | `seq:u32` | 256 KiB |
| Swift -> Python | `SHUTDOWN` | `0x08` | Empty | 256 KiB |
| Python -> Swift | `OFFER_SDP` | `0x81` | UTF-8 SDP offer | 256 KiB |
| Python -> Swift | `REMOTE_EVENT` | `0x82` | Raw UTF-8 JSON from `oai-events` | 256 KiB |
| Python -> Swift | `REMOTE_AUDIO` | `0x83` | Mono 24 kHz PCM16LE playback | 192 KiB |
| Python -> Swift | `FAILURE` | `0x84` | Sanitized UTF-8 error | 256 KiB |
| Python -> Swift | `PONG` | `0x85` | Echoed `seq:u32` | 256 KiB |
| Python -> Swift | `STATE` | `0x86` | Internal JSON state diagnostic | 256 KiB |

## Verification

Run from the repository root. Dependency installation may use the network. The tests use loopback and synthetic data.

```bash
# Sync pinned Python runtime (aiortc==1.17.2, av==19.1.0)
uv sync --project Transport --managed-python --python 3.12 --locked

# Python unit + real aiortc/PyAV subprocess loopback tests
Transport/.venv/bin/python -s -E -B -m unittest discover -s Transport/tests -v

# On macOS, run bridge fault injection and real WebRTC loopback tests
swift test -Xswiftc -warnings-as-errors --filter LiveTransportTests
```
