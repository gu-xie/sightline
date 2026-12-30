# Sightline

A macOS menu bar companion for dictation, a voice conversation about one window, and supervised tasks in T3 Code. One app owns the microphone and both shortcuts.

**[Download Sightline 0.1.3 for Apple silicon](https://github.com/gu-xie/sightline/releases/download/v0.1.3/Sightline-0.1.3-macos-arm64.dmg)** · [Release notes and checksum](https://github.com/gu-xie/sightline/releases/tag/v0.1.3)

Requires macOS 14.2 or later and an Apple silicon Mac. Open the DMG, drag **Sightline** to **Applications**, eject the disk image, then open Sightline from Applications. Look for the waveform icon in your menu bar. Python and the media libraries are bundled. T3 Code is optional.

**Upgrading from 0.1.0 or 0.1.1?** Quit Sightline and replace it in Applications once. Automatic updates begin with 0.1.2.

| Shortcut | What happens |
| --- | --- |
| **Right ⌘** | Tap to dictate, then tap again to finish. Or hold until the listening indicator appears and release to finish. |
| **Right ⌃** | Tap to start Live. Wait for **Listening** and the ready sound, then speak. Tap again to stop or cancel. |
| **Esc** | Cancel a recording, a pending review or a connection attempt when shortcut monitoring is active. |

![Sightline dashboard in the offline demo, sharing a sample window and showing estimated costs and T3 threads](images/sightline.png)

Sightline is an experimental fork of [disler/oai-video-agent](https://github.com/disler/oai-video-agent), inspired by [the original walkthrough](https://youtu.be/XZcVa0TcgEE). The native app uses OpenAI APIs directly and talks to T3 over MCP. It runs without herdr, pi, Superwhisper, an HTTP dashboard or a terminal multiplexer. The [upstream instructions](UPSTREAM.md), original apps and `justfile` remain for comparison. Those commands run the original project.

## Updates

The release app checks GitHub for stable updates at launch and every four hours while running. It downloads signed updates in the background and installs them when you quit. A down arrow in the menu bar indicates an update. To install sooner, finish any Live session or dictation and select the update in Sightline’s menu.

Use **Check for Updates…** in the menu or **Settings → Updates → Check now** for a manual check. Settings shows your version and last check. Turn off **Download and install on quit** for notifications only, or turn off **Check for updates automatically** for manual checks only.

## Try it without an API key

Quit any running instance first. To open the installed app with synthetic data, run this in Terminal.

```sh
open -na /Applications/Sightline.app --args --demo
```

The demo opens the dashboard with simulated devices, a sample T3 project and in-memory history. Try **Start Live → Share window → Share**, then **Dictate → Finish**. Use **Try a request** to review a simulated T3 launch. This mode leaves the microphone, screen, clipboard, global shortcuts, Keychain and network alone. Quit the demo from the menu bar before using the normal app.

## Set up the menu bar app

The app lives in the menu bar and has no Dock icon. Keep it in Applications before granting permissions or enabling **Open Sightline at login**. Local rebuilds may require renewed macOS permissions.

1. Open **Settings → Setup**. Save your own OpenAI API key in this Mac’s login Keychain. You can replace or remove it there. Provider access and billing are required for real sessions.
2. Allow **Microphone** for dictation and Live. **Input Monitoring** enables the two global shortcuts. The menu also has start and stop buttons. If Superwhisper still owns Right Command, disable that shortcut there to avoid double recording.
3. **Accessibility** enables direct text insertion in compatible fields. **Screen Recording** enables single-window sharing. Grant each only if you need that feature. Reopen the app if macOS requests it.
4. Use **Test locally…** to check shortcuts, watch a ten-second input meter or preview a single frame. **Test Live audio** uses Live’s voice processing and plays a short tone through the same output. This panel needs no provider key. While it is open, shortcuts are routed to the test. Losing focus clears the test capture.
5. Review **Settings → Live** for spending limits, standby and capture interval. T3 setup is optional.

### Dictate into another app

Place the cursor before pressing Right Command. The default gesture recognizes a hold after 300 ms. You can also choose tap-only or hold-only in **Settings → Dictation**. Chords are ignored or cancel the current hold. Clips are limited to five minutes and uploaded only after recording finishes.

Sightline uses [GPT-Transcribe](https://developers.openai.com/api/docs/guides/speech-to-text). Optional cleanup sends the transcript to Luna in a separate request. Up to 32 comma-separated vocabulary terms are included with transcription. Keep sensitive terms out of that field.

Direct insertion requires the same frontmost app, focused text element and selection when the result arrives. Secure input blocks recording. If insertion is unavailable or the cursor moved, the result stays available to copy for two minutes. Sightline changes the clipboard only when you choose **Copy**.

Dictation during Live suspends the Live microphone feed, playback and window sharing. Afterward Live audio returns to its previous mute state. **Resume window sharing explicitly** so newly inserted text stays private until you choose to share.

### Talk about a window

Right Control starts [GPT-Live 1.2 over WebRTC](https://developers.openai.com/api/docs/guides/voice-webrtc?api=live). Choose **Share window** or use **Start & Share** to send a single window at up to 1280 × 720 and one changed frame per second. You can slow this to every two or five seconds. System audio is excluded. **A covered window can still be visible to Live.**

#### Choose who answers

With capture stopped, open **Settings → Live → Backend model** and choose GPT-6.3 Astra, GPT-6.2 Astra, GPT-6.2 Sol, GPT-6.1 Terra or GPT-6 Luna. Luna is the default. Your OpenAI API project needs access to both GPT-Live and the selected model. The choice applies to the next session. Dictation and T3 worker settings are independent.

GPT-Live handles speech and quick exchanges such as “Can you hear me?” Sightline asks it to [delegate substantive questions](https://developers.openai.com/api/docs/guides/live-delegation) to the selected model and speak the result. The floating panel and **Dashboard → Activity** show when the backend actually receives work. You can turn off the local ready sound in **Settings → Live**.

#### If Live won’t start

An HTTP 400 means OpenAI rejected the startup request. It can have several causes. Sightline names the selected backend and shows guidance when OpenAI identifies a setting. Use **Copy details** on the alert to collect the app version, endpoint, model, HTTP status, recognized error code and parameter, and request IDs. The copy excludes API keys, recordings, transcripts, tool data, network addresses and raw error text.

When OpenAI explicitly rejects a T3 tool definition, **Start without T3** starts one new voice session with the same selected backend. T3 stays connected. The next regular **Start Live** offers the available tools again. If OpenAI identifies a model access problem, check that the project has both GPT-Live and the selected backend enabled.

#### If Live stays quiet

The microphone starts after the connection opens. Wait for **Listening** before speaking. The meter shows local input. **Speech recognized** means Live returned words. Your words stay out of the activity log.

| What you see | What to check |
| --- | --- |
| No meter movement | Stop Live. Use **Settings → Setup → Test locally… → Test Live audio**. Check the selected input and output under macOS **Sound**. If no audio buffers arrive for ten seconds, Live stops automatically. |
| The meter moves but speech goes unrecognized | In **Settings → Live**, set **Standby after** to **Never**. Start a fresh session and say “Can you hear me?” This bypasses speech wake-up and bills at the active rate. |
| Speech recognized, then no reply | Check the last activity and any model error in Dashboard. Verify your API project has model access and available quota. Check T3 before repeating a task. |
| A reply appears but you hear nothing | Read the caption in Dashboard. Check output volume and device, then run **Test Live audio** to check the local playback path. |

| Control | Effect |
| --- | --- |
| Mute | Stops sending microphone audio. Playback and an existing window share can continue. The Mac may keep its microphone indicator on. |
| Pause sharing | Stops new video. Past frames can remain in the conversation context. |
| Standby | By default, after 30 seconds of inactivity, the session stays connected and listens for speech. Sharing can continue. Standby still costs money. |
| Stop Live | Closes local media gates immediately, stops capture and requests session closure. Sightline waits up to 15 seconds for final usage, then terminates the peer. |

Screen lock, sleep and switching users shut down capture. Unlocking does not resume it. Ending Live does not undo a submitted task or cancel work that T3 has already accepted.

### Connect T3 Code

1. Start T3 Code with its CLI installed. In **Settings → T3 Code**, choose **Find T3 Code**. Sightline uses `t3 mcp url --json` for discovery. Check the environment before choosing **Connect…**. [T3’s outside-agent endpoint](https://t3.codes/docs/outside-agents) can be local or routed through T3 Connect.
2. Authorize access in your browser. Sightline uses OAuth with PKCE and a temporary loopback callback. Select the narrowest grant that supports the operations you need. Saved authorization can be forgotten with **Disconnect…**.
3. Select a project or **Scratch**. New project threads default to an isolated worktree based on `origin/main`. Adjust the base if your default branch differs. A remote base excludes local unpublished changes. Start a new Live session after changing the connection.
4. Try asking “Which threads are waiting?” or “Start a thread to review the error handling in this project.” Review the exact destination and message on your Mac. The approval expires after 45 seconds.

With T3 connected, [Live delegation](https://developers.openai.com/api/docs/guides/live-delegation) can list thread titles, statuses and short aliases in the selected project. Scratch lists only launches tracked by Sightline. Sending a message, launching, interrupting, answering a simple pending question or sharing an excerpt of a reply with OpenAI requires a local click. A reply preview is limited to 1,200 characters. New threads use `approval-required` mode. Existing threads must be supervised to receive new messages. Permission decisions stay in T3.

The app can watch accepted work after Live ends. Uncertain launches are checked by request ID after reconnecting. Sightline never automatically repeats an uncertain mutation. Review queued or uncertain work directly in T3. T3 maintains its own history and billing.

## Costs and data

- The menu bar shows the current Live estimate. **Dashboard → History** breaks out media and backend costs. Defaults are **$5 per session** and **$15 per day**. Live warns at 80% and stops capture when it detects the limit. Late usage and work already in flight can exceed a limit. T3 worker charges are excluded.
- Estimates use [OpenAI pricing](https://developers.openai.com/api/docs/pricing) and [Live usage](https://developers.openai.com/api/docs/guides/voice-latency-cost?api=live). The [rate table](Sources/SightlineCore/Usage.swift) is versioned in source. A `~` marks missing or estimated usage. Check provider billing for actual charges.
- The local SQLite database at `~/Library/Application Support/Sightline/usage.sqlite` stores usage and T3 operation metadata. Audio, screenshots, transcripts, task messages and replies stay out of that database. Preferences, including vocabulary and workspace settings, use macOS defaults. Credentials use Keychain.
- Real sessions send audio, any explicitly shared window, and permitted tool context to OpenAI. Selected T3 actions go to the connected environment. Live and cleanup request `store: false`. Provider retention policies still apply. Stopping capture cannot recall previously transmitted data.
- GitHub receives normal HTTPS request metadata such as your IP address and the updater’s user agent. The updater has no access to session content through Sightline and sends no API keys, audio, screenshots or T3 messages.

## Build from source

Development requires the Swift 6 toolchain, Command Line Tools and [uv](https://docs.astral.sh/uv/). The first build downloads the pinned [Sparkle](https://sparkle-project.org/) framework, a managed Python 3.12 runtime and the locked WebRTC dependencies. Local builds are ad hoc signed and do not contact the update feed.

```sh
git clone https://github.com/gu-xie/sightline.git
cd sightline
./scripts/build-app.sh
open dist/Sightline.app
```

To run the source build in demo mode instead, use `open -na "$PWD/dist/Sightline.app" --args --demo`.

## Verification

```sh
./scripts/verify.sh
```

Verification requires ShellCheck and, on macOS, FFmpeg with libx264 and a graphical login session. It builds the release app with Swift warnings as errors, checks Python lint and formatting, exercises synthetic audio/video over a real local WebRTC connection and drives the production SwiftUI controls offline. Screenshots and an MP4 are written under `.build/proof.*/`. No desktop recording, API key or paid session is required. Linux runs the portable Swift core and Python transport suites with Swift 6, SQLite development headers and uv.

On macOS, verification also upgrades a disposable app from a local signed feed and checks that disabled updates, older builds, mismatched apps and tampered files leave the installed copy alone.

See [architecture and test coverage](docs/architecture.md) and the [transport protocol](Transport/README.md) for details and remaining hardware checks.

The [distribution guide](docs/distribution.md) covers signed packaging, notarization, release checks and bundled dependencies.

[MIT license](LICENSE)
