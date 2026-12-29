# GPT-Live Screen Agent

> **Lead by voice. Agents do the work.**
> A GPT-Live 1.2 companion that watches your screen, listens, and runs pi agents and terminals in herdr from what you say.

📺 Watch this video to get the full breakdown of this codebase: **[GPT-Live Screen Agent on YouTube](https://youtu.be/XZcVa0TcgEE)**

Model release from OpenAI: [Introducing GPT-Live-1.2 with full-duplex video](https://openai.com/index/introducing-gpt-live-1-2/)

<p align="center">
  <a href="https://youtu.be/XZcVa0TcgEE"><img src="images/00_video_agents_hero.webp" alt="Video Agents: a laptop seen from above with two open hands and the OpenAI logo" width="850"></a>
</p>

<p align="center">
  <img src="images/01_live_agent_architecture.svg" alt="Animated architecture: you speak, GPT-Live delegates, the backend model calls tools, live.py drives herdr panes, agents report back" width="850">
</p>

GPT-Live hears you and sees your screen over WebRTC, but it cannot call your tools. It has exactly one function, `delegate`, which hands the request to a backend model. This app gives that backend model tools that start, steer, read and stop real agents in [herdr](https://herdr.dev) panes, then feeds each result back into the voice session so GPT-Live says it out loud. **You talk, the agents work, and the voice tells you when they are done.**

---

## Install

### Agentic Install

```bash
claude "/install"        # runs the /install slash command in Claude Code (or Pi, or your favorite agentic coding tool)
```

The `/install` command lives at `.claude/commands/install.md`. It checks macOS, uv, just, Swift, herdr and pi, confirms your API keys are set without printing them, installs the dependencies, the two Swift helpers and the `steer` CLI, checks herdr's pi integration and runs the offline tests. It never starts a paid session.

### Manual Install

**Prereqs:** macOS 14 or newer, [`uv`](https://docs.astral.sh/uv/), [`just`](https://just.systems), Xcode command line tools (`swiftc`), [`herdr`](https://herdr.dev) 0.9.0+ and [`pi`](https://github.com/earendil-works/pi) for agents.

```bash
cp .env.example .env                 # add OPENAI_API_KEY, and ELEVENLABS_API_KEY for speech files
just install                         # build the Swift helpers and steer, uv sync the app
herdr integration install pi         # lets herdr see when a pi agent finishes (herdr mode)
just check                           # offline tests, no paid calls
```

In macOS System Settings, Privacy & Security, grant the terminal app you use Screen Recording access for capture, Microphone for live and talk, and Accessibility for the automated demo and for agents that click and type. Restart the terminal if macOS asks. Use headphones: the app has no echo cancellation, so on open speakers the model hears its own voice.

---

## Why this exists

<p align="center">
  <img src="images/02_voice_and_screen.webp" alt="A voice waveform flowing into a monitor: the model hears you and sees the screen at once" width="750">
</p>

A voice model that sees your screen is a great narrator and a poor worker. It can tell you what changed, read an error, or check `37+58` before you press Enter, but it cannot open a terminal, run the tests or fix the file. Every real action has to leave the voice session, run somewhere else, and come back as words.

<p align="center">
  <img src="images/03_use_cases.webp" alt="Three panels: triage in a terminal, UI review in a browser, demos in a video editor" width="750">
</p>

This codebase builds that loop and measures it. GPT-Live leads, a backend model turns requests into tool calls, herdr gives every agent a visible pane, and every event lands in a log the dashboard and the terminal read. **The voice is the interface. The agents are the workforce. The log is the proof.**

---

## How it works

<p align="center">
  <img src="images/04_webrtc_transport.webp" alt="The Mac's screen and microphone stream over WebRTC to GPT-Live and its voice streams back" width="780">
</p>

One session is one WebRTC call to GPT-Live 1.2: screen frames and your microphone go up, its voice and events come down a data channel. When you ask for work, GPT-Live calls `delegate`, the backend model (`gpt-6.3-astra` at low reasoning) picks a tool, and `live.py` runs it on this Mac.

| Component | What it does | Where it lives |
|---|---|---|
| Session | WebRTC call, server events, recording, tool dispatch | `apps/screen-agent/live.py` |
| Media | Screen frames (2 a second, 720p) and audio tracks | `apps/screen-agent/media.py` |
| CLI | Commands, options, typed questions, the Calculator demo | `apps/screen-agent/agent.py` |
| Terminal output | One aligned line per event | `apps/screen-agent/console.py` |
| Agent modes | Agent tools over herdr's socket, or over pi RPC | `apps/screen-agent/herdr_mode.py`, `pi_mode.py` |
| Prompts | GPT-Live, backend and pi operator instructions | `prompt_engineering/` |
| Dashboard | Display-only view of a running or recorded session | `apps/dashboard/` |

```text
You -> GPT-Live --delegate--> gpt-6.3-astra --create_agent--> live.py --socket--> herdr pane: pi --steer--> this Mac
You <- GPT-Live <-- session.commentary.append ("Agent scout finished...") <-- live.py <-- herdr agent state
```

### What the terminal shows

A session prints one line per event: the time since it started, who it came from, then the text. This is a real run.

```text
          setup     Agents: pi mode. Each agent is a private pi process.
          setup     Recording .data/runs/20261221-122306
  0:01.9  session   started, gpt-live-1.2
  0:06.2  you       Please save a note that says the probe ran, then tell me the file name
  0:09.4  gpt-live  hands the request to the backend
  0:09.6  gpt-live  Okay, saving that note.
  0:10.6  tool      save_note called: text=The probe ran.
  0:10.6  tool      save_note returned in 0 ms: saved=True, file=notes.md
  0:10.9  backend   asks for save_note  (2,663 in, 21 out)
  0:12.5  backend   Saved “The probe ran” in notes.md.  (2,707 in, 14 out)
  0:14.9  session   closed  (server count: 15 s active, 0 s paused)
```

- **L1** Speech arrives a word at a time from both speakers at once, so it is printed as whole sentences. A sentence shows the time it started.
- **L2** An event that arrives while a sentence is being spoken waits for that sentence, for at most 5 seconds. After that it cuts in, and both halves of the sentence are marked with `…`.
- **L3** A `backend` line is what the backend model wrote, or the tool it asked for, then its tokens. The `tool` lines are that tool running in this app.
- **L4** In a terminal each name has the dashboard's colour and long text wraps under the text column. Set `NO_COLOR` to turn colour off. Piped output is plain.
- **L5** `events.jsonl` in the run folder keeps every event in full. `console.py` owns the terminal lines.

### Architecture animation

The hero image is `app_docs/architecture/live-agent-architecture.svg`: herdr mode in six steps over 21 seconds, one SVG with CSS animation and no scripts. Every card and label stays visible and only the light, glow, caption and progress track move, so GPT-Live can explain the system from any frame.

```bash
just arch                                                                         # open it
python3 app_docs/architecture/build_architecture.py app_docs/architecture/live-agent-architecture.svg   # rebuild after editing labels or prices
```

Verified on 21 Dec 2026. GPT-Live, fed the loop at the size a full display arrives (1112 by 720), listed the six steps, read both price lines and described the herdr panes.

---

## Commands

```
just agent live                                  # main display + microphone, up to two hours, herdr mode (paid)
just agent live display 20                       # the same with a 20 minute limit, the longest is 120 (paid)
just agent live display 120 herdr --fps 1 --standby 0   # options after the three names (paid)
just agent live display 120 pi                   # pi mode: private pi processes, no herdr (paid)
just agent live-ipi                              # herdr mode, agents booted by your ipi shell function (paid)
just agent reset                                 # close the live-agents workspace and clear agent scratch work, --force while a session runs
just agent watch                                 # typed questions about the main display, five minutes (paid)
just agent explain calculator                    # explain one window once and disconnect (paid)
just agent demo '12*12'                          # scripted Calculator prediction test (paid)
just agent talk 60                               # microphone and speaker for 60 seconds (paid)
just agent windows                               # list this Mac's window ids, no call
just agent review                                # read the latest local transcript offline
just dash                                        # dashboard on the newest run, no call
just arch                                        # open the architecture animation
just check                                       # offline tests for the agent and the dashboard
```

`--fps 1` sends one screen frame a second instead of two. `--standby 0` keeps GPT-Live active instead of pausing after 30 quiet seconds. For another window, pass an id from `just agent windows` in place of `display` or `calculator`. During a typed session, `/explain`, `/changes`, `/next`, `/status`, `/agents`, `/help` and `/quit` work. Every mode saves the model's audio to `narration.wav` in `apps/screen-agent/.data/runs/<timestamp>/`.

---

## Tools and delegation

<p align="center">
  <img src="images/07_delegation_chain.webp" alt="You speak to GPT-Live, which delegates to the backend model, which calls save_note, create_agent or steer_agent, and the result returns to GPT-Live" width="780">
</p>

GPT-Live has no custom tools of its own. Ask it to list its tools and it names only `delegate`. Custom tools go on the backend, and the delegation mode is fixed when the session is created.

| Mode | Who receives `delegate` | Where tools go |
|---|---|---|
| **Responses (used here)** | An OpenAI backend model, `gpt-6.3-astra` at low reasoning. | `delegation.responses.tools`. This app runs them. |
| Client | Your own code. | Anything you run, such as pi, a local model or a software factory. |

### Example tool

`save_note` appends a line to `notes.md` in the session folder. Run `just agent live` and say or type “Save a note that says hello.”

- **T1** `NOTE_TOOL` in `live.py` defines the tool.
- **T2** `delegation.responses.tools` in `session_config` registers it on the backend. Parallel tool calls are off.
- **T3** `Live.call` runs the tool, returns the result with `response.item.create`, then sends `response.create` so the backend continues. An unknown tool name returns an error to the backend and runs nothing.
- **T4** `prompt_engineering/live-agent/system-prompt.md` tells GPT-Live to delegate note requests. GPT-Live learns what the backend can do only from its instructions or from text on the screen, and it can repeat a wrong tool name it reads on screen.

To add a tool, add its definition to `tools` in `session_config`, dispatch it in `Live.call`, and name the capability in `system-prompt.md`.

### Prompts

| File | Sent as |
|---|---|
| `live-agent/system-prompt.md` | GPT-Live session instructions. |
| `live-agent/backend-prompt-herdr-mode.md` | Backend model instructions in herdr mode. |
| `live-agent/backend-prompt-pi-mode.md` | Backend model instructions in pi mode. |
| `pi-operator/system-prompt.md` | Appended to each pi agent's system prompt in both modes. |

GPT-Live rewrites a request when it delegates. Without an instruction it dropped the word agent and the name, and the backend opened a terminal with the wrong name. `system-prompt.md` now tells it to delegate in the person's own words.

### Client delegation

This app does not implement client delegation. Use it when your own code, pi or a factory should be the backend.

- **C1** GPT-Live sends `session.delegation.created` with a delegation id. The event carries no request text and no audio.
- **C2** Your code rebuilds the request from the `session.input_transcript.delta` and `session.output_transcript.delta` events and its own state.
- **C3** Return a result with `session.commentary.append` for words GPT-Live should say, or `session.thinking.append` for context it should use silently. Both take the saved `delegation_id` and up to 500 tokens of `content`.

See the [Live delegation guide](https://developers.openai.com/api/docs/guides/live-delegation.md).

---

## Agent tools

<p align="center">
  <img src="images/08_herdr_agent_grid.webp" alt="GPT-Live connected to a herdr workspace named live-agents with eight panes in two rows of four, scout marked done" width="780">
</p>

The backend model has tools that create, list, view, steer, interrupt and delete agents. Two modes run them. The mode is the third argument of `just agent live` and the second of `just agent watch`.

| | herdr mode (default) | pi mode |
|---|---|---|
| Where an agent runs | **A pane in herdr, visible on screen.** | A private `pi --mode rpc` process with no terminal. |
| What the tools read | herdr's socket API: every agent, its state, its screen and its session file. | Events from the pi processes this app started. |
| Kinds | `pi` agents and plain `terminal` commands. | `pi` agents only. |
| Scope | Every agent in herdr, including ones you started by hand. | Only agents this session started. |
| When the session ends | Panes stay open in herdr. The next session finds them. | Agents stop. |
| Needs | herdr running and `herdr integration install pi`. | pi on PATH. |

### herdr mode

| Tool | herdr API it uses | What it does |
|---|---|---|
| `create_agent` | `workspace.create` or `pane.split`, then `agent.start` and `agent.prompt` | Open a pane and start a pi agent, or run one shell command with kind `terminal`. Returns at once. |
| `list_agents` | `agent.list`, `workspace.list` | Every agent and terminal herdr knows: kind, status, workspace, folder. |
| `view_agent` | `agent.read`, `agent.get`, `pane.process_info` | The screen text. For pi, also the last message, recent actions and cost from its session file. |
| `steer_agent` | `agent.prompt`, or `pane.send_input` for a terminal | A new instruction, or another command. A working agent gets it before its next step. |
| `interrupt_agent` | `pane.send_keys` | Escape in an agent, Control-C in a terminal. The pane stays open. |
| `send_keys` | `pane.send_keys` | Keys in a pane, to answer a question on its screen. |
| `delete_agent` | `pane.close` | Close a pane that was started by voice. |

- **H1** Say “Start an agent named scout to …” for a pi agent, or “Open a terminal named tests and run …” for a command. The word agent or terminal decides the kind.
- **H2** Voice-started panes open in one herdr workspace named `live-agents`, up to eight at once. Each new pane splits the largest one across its longer side, so four panes are two rows of two, eight are two rows of four, and the gap a deleted pane leaves fills first. Opening them never moves your focus.
- **H3** The app waits on herdr's agent state. When a turn ends it sends `session.commentary.append` and GPT-Live says the result. For pi the result is the last message in its session file. For other agents it is the screen text after the message. `blocked` is announced as “needs input”, and `send_keys` answers it. An interrupt is not announced.
- **H4** A terminal becomes a named herdr agent because the app reports its state with `pane.report_agent`. It is working while a command holds the foreground.
- **H5** `delete_agent` only closes panes in `live-agents`. Agents you started by hand can be viewed, steered and interrupted by voice, but only closed in herdr.
- **H6** The session targets the herdr session of the pane it runs in. Outside herdr it uses the default session, or the one named in `HERDR_SESSION`.
- **H7** Type `/agents` in the live terminal to list agents without a model call. Agents use pi's default model at low thinking. Set `PI_AGENT_MODEL` or `PI_AGENT_THINKING` to change that.
- **H8** `just agent live-ipi` starts agents with your own pi command. The app types `ipi --name <name> --append-system-prompt <operator prompt>` into the new pane, waits for herdr to detect pi there, names the agent and sends the task. Any command works with `--pi "<command>"` on `agent.py live`.
- **H9** At eight agents `create_agent` starts nothing. Its answer names the agents that are free and the ones that are busy, and the backend asks you whether to reuse a free one or delete some.
- **H10** An agent's name stays taken for as long as herdr has a pane with it, also after its session ended. `just agent reset` closes the `live-agents` workspace, which frees every name, and deletes `agents/<name>/work` in every run folder. Logs, recordings, notes and project folders stay.

Verified on 21 Dec 2026 with herdr 0.9.0 and pi integration v8: all seven tools passed against real herdr and real pi. Through voice in run `20261221-085858`, four spoken requests created a pi agent, steered it, read its last message and cost, and deleted it. That 105 second call cost about $0.42 in backend tokens, $0.12 for Live and $0.04 for pi.

### pi mode

Each agent is one `pi --mode rpc` process started by this app with the operator prompt appended. The six tools are `create_agent`, `list_agents`, `view_agent`, `steer_agent`, `interrupt_agent` and `delete_agent`.

- **G1** When an agent finishes or fails, GPT-Live says the result without being asked.
- **G2** Each agent writes `agents/<name>/events.jsonl` in the session folder. With no project folder it works in `agents/<name>/work`.
- **G3** Eight agents at once. Agents stop when the live session ends, so pass more minutes for longer work. Dialogs from pi extensions are declined, because nobody is at the agent's terminal.

Verified on 20 Dec 2026 through voice in run `20261220-195120`: a 65 second call, about $0.45 in backend tokens, $0.08 for Live and $0.02 for pi. In both modes agents operate the screen with the [`steer` skill](.claude/skills/steer/SKILL.md), which drives the Swift CLI in [`apps/steer`](apps/steer/README.md).

---

## Dashboard

<p align="center">
  <img src="images/05_dashboard.webp" alt="The display-only dashboard: timeline of who is active, event stream, response times, cost split between GPT-Live and the backend, and agents" width="780">
</p>

`just dash` opens a display-only dashboard on the newest run. It reads the same `events.jsonl` the session writes and has no path back into the call, so it cannot break a live session and works the same on a recorded one. It shows who is active over the last 90 seconds, the event stream with what the backend wrote and asked for, response times, the cost split between GPT-Live and the backend with the rate billed right now, the reasoning model's tokens, every agent, and every tool as a TypeScript definition. See [`apps/dashboard/README.md`](apps/dashboard/README.md).

```bash
just dash                                  # newest run, follows a live session
just dash sample                           # replay the bundled herdr run
just dash replay 20261221-085858 4         # replay a recorded run at 4x
```

---

## Context resets and standby

<p align="center">
  <img src="images/06_context_meter.webp" alt="Two film strips: a full 60 minute strip and a 5 minute strip, the screen video filling GPT-Live's context" width="750">
</p>

GPT-Live has a 128,000 token context window, and the screen video fills it even when nobody speaks. At 90% it starts a replacement voice engine inside the same session that keeps the startup instructions and at most 8,192 tokens of recent messages and a summary. The call stays up, no event announces it, and the dashboard's context meter falls from 90% to about 4%. The backend model and the agents are not affected. Source: OpenAI's [Managing sessions](https://developers.openai.com/api/docs/guides/live-conversations.md) guide.

Measured on 21 Dec 2026 in five 80 second sessions. **Frame rate decides how often it resets, up to two frames a second.** Four frames a second filled the window exactly as fast as two, and resolution barely matters.

| Screen video sent | Context filled per minute | Reset every |
|---|---|---|
| 4 frames a second at 720p (`--fps 4`) | 8.25% | 10.9 minutes |
| 2 frames a second at 720p (default) | 8.25% | **10.9 minutes** |
| 4 frames a second at 360p | 7.64% | 11.8 minutes |
| 1 frame a second at 720p (`--fps 1`) | 4.54% | 19.8 minutes |
| 1 frame every 5 seconds at 720p (`--fps 0.2`) | 1.61% | **56 minutes** |

`just agent live` and `live-ipi` go to standby after 30 seconds with no speech from either side. `--standby SECONDS` (5 to 60) changes that and `--standby 0` turns it off. Standby costs $0.02 a minute instead of $0.07, and only microphone speech wakes it (a typed question counts, because it is spoken into the call).

- **S1** An agent that finishes during standby is not announced. The server holds the update until speech wakes the session (run `20261221-125636`).
- **S2** After waking, the held update entered GPT-Live's context 0.4 seconds later, but GPT-Live answered the question and did not mention it (run `20261221-130231`). Ask “any agent updates?” after a quiet stretch.
- **S3** Four of four sessions started with standby 30 heard their first question (runs `20261221-130115` to `-130213`).

---

## Calculator demo and a second Mac

<p align="center">
  <img src="images/10_calculator_trial.webp" alt="Calculator showing 37 + 58, a spoken 95, and the Enter key" width="750">
</p>

The scripted demo is the proof that the model reads the screen. It opens Calculator, clears it, types the problem one key at a time, and asks GPT-Live for the answer before Enter.

```bash
just agent demo '12*12'          # on this Mac
just agent review                # read the transcript
just mini demo 60-18             # the same on a second Mac over SSH
just mini fetch                  # copy Mini runs to apps/screen-agent/.data/mini/<timestamp>/
```

<p align="center">
  <img src="images/11_prediction_gate.webp" alt="A spoken prediction and the local answer must match before the Enter key is pressed" width="750">
</p>

Use one operator from `+`, `-` or `*`, two integers from 0 to 99 and a result from 0 to 999. Quote multiplication to avoid shell expansion. Python computes the expected result locally, and the model receives only screen frames and spoken prompts. **An incorrect final number, a timeout or a changed image prevents Enter.** After Enter, the test requires different pixels and a matching spoken result, and saves `before.jpg` and `after.jpg`.

The demo reuses three MP3s in `apps/screen-agent/.data/prompts/`. If they are missing, run `just speech prompts` once (paid, ElevenLabs).

### Share one window

<p align="center">
  <img src="images/09_selected_window.webp" alt="A desktop with one window selected for sharing" width="750">
</p>

`just agent windows` and `just mini windows` list window ids, app names, dimensions and positions. Pass an id to `explain`, `watch` or `live` to share only that window. Window ids change when an app reopens, and an unavailable id stops the session setup. It never falls back to the full display.

```bash
just mini explain 41626          # explain one Mini window once (paid)
just mini watch 41626            # keep asking typed questions about it (paid)
just mini deploy                 # sync source to the Mini, install and test
```

`just mini` runs on a second Mac over SSH. Set `MINI_HOST=user@host` in `.env`, connect with `ssh` once to accept its host key, and use Screen Sharing to see and operate it. `just mini deploy` syncs to `~/Docs/projects/oai-video-agent` and installs the OpenAI credential over SSH with owner-only permissions. All `just agent` commands target the machine running just. Use `just mini` to target the second Mac.

---

## Folder structure

```
oai-video-agent/
├── README.md                        # this file
├── justfile                         # task runner, modules below
├── .env.example                     # OPENAI_API_KEY, ELEVENLABS_API_KEY
├── LICENSE                          # MIT
├── just/{agent,dash,mini,speech}/   # recipes per command group
│
├── apps/
│   ├── screen-agent/                # the GPT-Live session
│   │   ├── agent.py                 # CLI, options, typed questions, Calculator demo, reset
│   │   ├── live.py                  # WebRTC session, events, recording, tool dispatch
│   │   ├── console.py               # one aligned terminal line per event
│   │   ├── media.py                 # audio and screen tracks
│   │   ├── agents.py                # shared helpers, mode loader, agent limit
│   │   ├── herdr_mode.py            # herdr socket client and the seven agent tools (default)
│   │   ├── pi_mode.py               # pi agents over RPC and the six agent tools
│   │   ├── calculator.swift         # window listing and restricted key events
│   │   ├── screen.swift             # one ScreenCaptureKit stream of the display or a window
│   │   ├── problem.py               # expression parser and prediction check
│   │   ├── review.py                # offline transcript replay
│   │   ├── transcribe.py            # ElevenLabs speech to text
│   │   ├── speak.py                 # ElevenLabs text to speech
│   │   └── tests/                   # offline checks, fake_herdr.py and fake_pi.py stand-ins
│   ├── dashboard/                   # display-only dashboard: server.py, fold.py, index.html
│   └── steer/                       # Swift CLI that pi agents use to see, click and type
│
├── prompt_engineering/
│   ├── live-agent/                  # GPT-Live and backend model prompts
│   └── pi-operator/                 # appended to every pi agent
│
├── app_docs/
│   └── architecture/                # looping architecture SVG and its builder
│
├── images/                          # README images, numbered for narrative order
└── .claude/
    ├── commands/                    # /prime and /install
    └── skills/steer/                # how pi agents operate the Mac
```

---

## Where it can still fail

- **Echo on open speakers.** The app has no echo cancellation, so GPT-Live can hear and answer itself. Use headphones. In live, the microphone mutes while a typed question plays.
- **Silent context resets.** Every 10.9 minutes at the default frame rate GPT-Live drops older detail and all video. Lower `--fps` for long sessions and restate what matters after a reset.
- **Quiet results in standby.** An agent that finishes while GPT-Live is in standby is not announced. Ask for updates, or run with `--standby 0`.
- **Agent state is only as good as herdr's integration.** With the outdated claude integration (v7), herdr showed a Claude Code agent as idle while it was still writing, so a long task was announced early. The startup check prints the update command, and the app waits 1.5 seconds before it trusts an idle state from a non-pi agent.
- **Sampled video.** Frames arrive at most two a second, so short events can be missed. Pause on details and enlarge small text.
- **A locked screen.** Capture and the steer skill both stop. Unlock the Mac, or the second Mac through Screen Sharing.
- **Recording the screen at the same time.** `live`, `watch` and `talk` work next to a QuickTime recording, because one stream stays open for the whole session. If it drops, it restarts and the last frame is used for up to 15 seconds. The Calculator demo still takes one screenshot per frame, so do not record during it.
- **Not verified yet:** a pi agent operating an app through steer, and a spoken answer to a blocked agent. The second is covered by offline tests and a direct tool run.

`just check` uses synthetic images, audio and simulated session events, so it needs no live call or desktop permissions. It covers input validation, arithmetic, before and after evidence, transcript separation, capture failures, server closure, tool calls, the terminal console, the agent tools in both modes against stand-in herdr and pi servers, and the dashboard. The paid demo additionally exercises macOS, WebRTC, live inference and the real Calculator window.

---

## License

MIT — see [`LICENSE`](LICENSE).

---

## Want To Master Agentic Engineering?

What if this voice-led agent fleet never stopped? Infinite Agentic Engineering teaches you to compose agents and code into living software that builds, tests, maintains and defends your systems, without you. [Start Infinite Agentic Engineering](https://agenticengineer.com/ia3-pre-launch?y=oai-video).

Follow the [IndyDevDan YouTube channel](https://www.youtube.com/@indydevdan) to improve your agentic coding advantage.

---

Stay Focused and Keep Building

- IndyDevDan
