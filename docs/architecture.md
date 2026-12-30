# How Sightline works

The native app owns the session. T3 Code owns workspaces, model selection, permissions and long-running coding tasks. The voice model sees a small set of typed tools. It has no shell or direct MCP credentials.

```mermaid
flowchart LR
    Keys["Right ⌘ / Right ⌃ / menu"] --> Coordinator
    Coordinator --> UI["Menu, dashboard, settings"]
    Coordinator <--> Ledger["SQLite usage and operations"]
    Vault["macOS Keychain"] --> Swift["OpenAI HTTPS client"]
    Coordinator --> Swift
    Swift --> API["Transcription, cleanup, Live signaling"]
    Mic["AVAudioEngine"] --> Coordinator
    Window["ScreenCaptureKit"] --> Coordinator
    Coordinator <-->|"private pipes"| Peer["Bundled WebRTC peer"]
    Peer <-->|"audio, video, events"| Live["OpenAI Live"]
    Live <-->|"delegated responses"| Router["Luna or Sol"]
    Coordinator <-->|"typed calls and results"| Review["T3 review and thread tracking"]
    Review <-->|"OAuth and MCP"| T3["T3 Code"]
```

## Where to make changes

| Path | Responsibility |
| --- | --- |
| [Sightline](../Sources/Sightline) | SwiftUI and AppKit, shortcut monitoring, insertion, device ownership and reviewed T3 actions |
| [SightlineCore](../Sources/SightlineCore) | Portable session and gesture state machines, provider payloads, pricing and SQLite |
| [MediaKit](../Sources/MediaKit) | Voice processing, resampling, playback queues and filtered single-window capture |
| [LiveTransport](../Sources/LiveTransport) and [Transport](../Transport/README.md) | Bounded IPC, ephemeral peer, codecs and teardown |
| [T3Kit](../Sources/T3Kit) | CLI discovery, OAuth, Keychain credentials, MCP sessions, JSON and SSE |

## Session ownership

1. A passive modifier monitor tracks the right-side key codes and cancels a candidate when a chord intervenes. It never retains key text. The same main-actor coordinator handles menu actions. Local checks borrow devices exclusively and consume the shortcuts while open.
2. Dictation uses a bounded in-memory recording. It snapshots an eligible accessibility element and selection, stops input, checks the budget and posts a WAV for transcription. An optional cleanup request has its own budget check. Insertion rechecks the target. Copy is always explicit.
3. Live creates one bundled peer, exchanges an SDP offer and answer with `POST /v1/live/sessions` and waits for session startup before enabling microphone delivery. The speaker can request analysis even when T3 is disconnected. A video transceiver exists from the first offer. Its source stays detached until the user chooses a window.
4. The coordinator checks separate Live, dictation and screen generation numbers before accepting delayed work. Starting dictation pauses Live and invalidates the current screen source. A stopped or superseded operation cannot restart the camera-free window feed. Stopping Live locally takes priority over collecting final usage.
5. A ledger reservation precedes each billed request. The Live meter interpolates between cumulative reports and deduplicates backend usage by response ID. Explicit rejection releases an estimate. An ambiguous disconnect leaves an estimate. History uses the local calendar date at session start. The daily and session limits are local safeguards, so protect the provider account independently.

## Live feedback

GPT-Live 1.2 owns the WebRTC voice track. The selected Responses backend handles delegated questions, including vision requests without a T3 connection. It stays fixed for a session so metering and History retain the correct rates. GPT-Live decides when to delegate. A recorded backend request confirms the handoff.

The ready sound plays locally after the microphone delivers its first packet. The [signal monitor](../Sources/SightlineCore/LiveSignal.swift) separates microphone levels, input transcript events, backend requests, spoken captions and received reply audio. It stores no spoken text. Audio levels are hints and never decide which frames are transmitted. Ten seconds without input packets while the microphone should be streaming stops Live. Quiet packets, mute and dictation do not trigger that timeout.

### Startup errors

The HTTP client handles [request errors](https://developers.openai.com/api/docs/guides/error-codes) before accepting a WebRTC answer. When an HTTP 400 explicitly identifies an unsupported acknowledgement delay, speech threshold or reasoning effort, the client can submit one corrected offer with that setting omitted. The corrected offer keeps the same SDP, models, standby policy, storage choice, billing tier, token cap and tool permissions. A cancellation or a no-retry header stops recovery. Ambiguous errors, failed connections, recordings, tool calls and established sessions never use this path.

A terminal rejection releases the local cost reservation. An ambiguous failure after the corrected offer keeps the estimate. An explicit T3 schema rejection offers a separate, user-initiated session without thread tools. The UI retains only known fields and [request IDs](https://developers.openai.com/api/reference/overview) in memory until dismissal or the next start. The request body and provider message stay out of the alert and clipboard.

## T3 authorization and recovery

The model gets only the intersection of its tool allowlist and the connected environment’s advertised capabilities. The host resolves aliases to real IDs. Thread titles and assistant replies are untrusted content. Launches, sends, interruptions, question responses and reply sharing require a review tied to the same session and workspace. A stale approval cannot be applied to a different proposal. Stopping Live cancels pending reviews. Existing work remains in T3.

Mutations are recorded locally before dispatch. A request ID is sent when supported. The ledger retains scope, operation type, thread/run IDs, stage, timestamps and unread state. It omits task text. Reconnection checks uncertain launches within the matching endpoint and project and refuses ambiguous results. Accepted operations can use a bounded long poll per run with delegated work settlement enabled. Dashboard updates and unread state do not require keeping a paid Live connection open.

## Software updates

Only packaged releases start [Sparkle](https://sparkle-project.org/). The native host calls `SoftwareUpdates.start` at launch, checks immediately if enabled, and lets Sparkle manage the four-hour schedule, preferences, verification, download and replacement. The menu and Settings observe the same updater. Scheduled releases appear in the menu bar without interrupting work. A manual check opens Sparkle’s update window.

An update waits for normal quit. The coordinator also checks whether it is safe to relaunch when a user asks to install immediately, including if recording began after opening the update window. Live, dictation, a pending result, a device test, a credential write, a pending T3 decision or send, and privacy stops block a restart. Demo and proof runs simulate update status without starting the updater.

The latest stable GitHub release hosts a [signed feed](https://github.com/gu-xie/sightline/releases/latest/download/appcast.xml) with one versioned download. The app pins the Ed25519 public key, requires its bundle identifier in the signed feed and checks the DMG signature before extraction. The [distribution guide](distribution.md) describes how to sign and publish the final stapled image.

## Verification boundaries

Run `./scripts/verify.sh` in a macOS GUI login session. The script builds the bundle, verifies the local signature, runs Swift and Python tests and records the packaged app’s offline walkthrough. The proof renderer injects clicks into its own window and captures only its own native views. It uses synthetic devices and services. It does not capture the desktop or inject system-wide input.

- [Session simulation](../Tests/SightlineCoreTests/StateTests.swift) checks 2,000 deterministic seeds with 180 transitions each, including stale and out-of-order callbacks.
- [Transport tests](../Transport/tests/test_transport.py) negotiate real local WebRTC, decode audio and video, and exercise pause, replacement, backlog and shutdown.
- [App loopback](../Tests/SightlineTests/LoopbackTests.swift) drives the real controller, OpenAI client and bridge through a local responder with synthetic media. The first-turn test withholds recognition and reply audio until the peer decodes eight non-silent Opus frames. It checks the Astra request and usage without a T3 connection. The verification script sets `SIGHTLINE_TEST_BUNDLE` to test the embedded peer.
- [T3 wire tests](../Tests/SightlineTests/T3WireTests.swift) drive the thread controller and MCP client across HTTP with synthetic authorization, lost responses, expired sessions and interrupted or queued work.
- The portable Swift core and Python transport tests run on Linux. AppKit, ScreenCaptureKit, the Swift T3 client and the bundled application require macOS.

### First device trial

On a Mac, use **Test locally…** with a harmless window before enabling a remote session. Check that a normal Command shortcut does not start recording. Close the panel when finished.

Real provider trials incur charges. With your own API access, dictate a short phrase into a blank document and repeat after moving the cursor to verify the copy fallback. Start Live, select a non-sensitive window, pause, stop and compare History with provider usage. Check macOS capture indicators and audio routing with your actual microphone and speakers. A real T3 browser grant, project permissions and any coding work must be verified separately in the intended T3 environment. These device and provider behaviors are outside the automated proof.
