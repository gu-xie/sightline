import SwiftUI
import SightlineCore

struct Dashboard: View {
    var app: Coordinator
    @State private var history = false
    var body: some View {
        VStack(spacing: 18) {
            HStack(spacing: 10) {
                Image(nsImage: SightlineBrand.mark(size: 36))
                Text("Sightline").font(.system(size: 22, weight: .bold, design: .rounded))
                if app.runtime.offline { OfflineBadge() }
                Spacer()
                Picker("Dashboard view", selection: $history) {
                    Text("Overview").tag(false)
                    Text("History").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 178)
                SymbolButton("Settings", "gearshape") { app.open(.settings) }
            }
            Notice(app: app)
            if history {
                HistoryView(app: app)
            } else {
                LiveStrip(app: app)
                UsageStrip(app: app)
                HStack(alignment: .top, spacing: 16) {
                    ThreadsSection(app: app).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .panel()
                    ActivitySection(app: app).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .panel()
                }
            }
            HStack(spacing: 5) {
                Image(systemName: "lock.shield")
                Text(app.runtime.offline ? "Sample data only. No devices, clipboard or network." :
                        "Audio, images and transcripts stay out of local history.")
                Spacer()
                Text("USD estimates exclude T3 workers.")
            }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 24).padding(.vertical, 20)
        .frame(minWidth: 800, idealWidth: 880, minHeight: 626, idealHeight: 688)
        .background(Color(nsColor: .windowBackgroundColor)).tint(.sea)
    }
}

private struct LiveStrip: View {
    var app: Coordinator

    private var description: String {
        if app.state.dictation == .listening { return "Listening for dictation" }
        if app.state.dictation == .transcribing { return "Transcribing your words" }
        if app.state.live == .connecting { return "Connecting securely" }
        if app.state.live == .closing { return "Capture stopped" }
        if app.state.sharing { return "Sharing \(app.window?.appName ?? "one window")" }
        if app.state.live.connected { return app.liveTitle }
        if app.window != nil { return "\(app.window?.appName ?? "Window") selected for Live" }
        return app.keyReady && app.permissions.microphone ? "Ready when you are" : "Set up your microphone"
    }

    private var subline: String {
        if app.state.dictation != .idle && app.state.live.connected { return "Live audio and video paused. The session remains billable." }
        if app.state.live == .connecting { return app.liveHint }
        if app.state.live == .closing { return "Waiting briefly for final usage." }
        if app.state.live.connected, !app.captions.isEmpty,
           [.speaking, .replying, .missingPlayback].contains(app.livePhase) { return app.captions }
        if app.state.sharing { return app.liveTitle + "  ·  Visible even when covered" }
        if app.state.live.connected && app.hasShared { return "Sharing paused. Earlier images remain in context." }
        if app.state.live.connected { return app.liveHint }
        return "Right ⌘ to dictate    ·    Right ⌃ for Live"
    }

    var body: some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    DotLabel(label: app.state.isBusy ? app.status : "Capture off",
                             color: app.state.isBusy ? .tide : .white.opacity(0.65))
                    if app.state.live.connected {
                        Text(elapsed(app.meter?.record.seconds ?? 0)).monospacedDigit()
                        Text(app.liveRouter.label).foregroundStyle(Color.tide)
                        if let context = app.context {
                            Text("\(Int(context * 100))% context").foregroundStyle(.white.opacity(0.72))
                        }
                        if app.state.muted { Image(systemName: "mic.slash.fill") }
                        else { LiveLevel(app: app).foregroundStyle(Color.tide).frame(height: 15) }
                    }
                }.font(.callout)
                Text(description).font(.system(size: 25, weight: .semibold, design: .rounded))
                    .lineLimit(1).minimumScaleFactor(0.76)
                Text(subline).foregroundStyle(.white.opacity(0.78)).lineLimit(1).truncationMode(.head)
                    .help(subline)
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 14) {
                HStack(spacing: 10) {
                    Button(action: app.toggleDictation) {
                        Label(app.state.dictation == .idle ? "Dictate" : (app.state.dictation == .listening ? "Finish" : "Cancel"),
                              systemImage: app.state.dictation == .idle ? "waveform" : "stop.fill")
                    }
                    .buttonStyle(HeroButton(light: false))
                    .disabled(app.state.live == .connecting || app.state.live == .closing)
                    Button(action: app.toggleLive) {
                        Label(app.liveLabel, systemImage: app.state.live == .off ? "play.fill" : "stop.fill")
                    }
                    .buttonStyle(HeroButton(light: true, stop: app.state.live != .off))
                    .disabled(app.state.live == .closing || (app.state.live == .off && app.state.dictation != .idle))
                }
                HStack(spacing: 14) {
                    if app.state.live.connected {
                        Button(action: app.toggleMute) {
                            Label(app.state.muted ? "Unmute" : "Mute", systemImage: app.state.muted ? "mic" : "mic.slash")
                        }
                    }
                    if app.state.sharing || app.state.screenStarting {
                        Button(action: app.pauseScreen) { Label("Pause sharing", systemImage: "pause.rectangle") }
                    } else if app.window != nil {
                        if app.state.live.connected {
                            Button("Resume sharing", action: app.startScreen)
                        }
                        Button("Clear window") { app.window = nil }
                    } else {
                        Button(action: app.chooseWindow) {
                            Label(app.state.live.connected ? "Share window…" : "Choose window…", systemImage: "macwindow.badge.plus")
                        }
                    }
                }.font(.system(size: 12, weight: .medium)).buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.9))
                    .disabled(app.state.dictation != .idle || app.state.live == .closing || app.state.live == .connecting)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 24).padding(.vertical, 22)
        .background(LinearGradient(colors: [Color.deep, Color(red: 0.038, green: 0.23, blue: 0.255)],
                                   startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 17))
    }
}

private struct HeroButton: ButtonStyle {
    var light: Bool
    var stop = false
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold)).fixedSize()
            .padding(.horizontal, 16).frame(height: 36)
            .foregroundStyle(light && !stop ? Color.deep : .white)
            .background(stop ? Color(red: 0.75, green: 0.19, blue: 0.22) : (light ? .tide : .white.opacity(0.15)),
                        in: RoundedRectangle(cornerRadius: 10))
            .opacity(configuration.isPressed ? 0.75 : (enabled ? 1 : 0.45))
    }
}

struct UsageStrip: View {
    var app: Coordinator
    var body: some View {
        let daily = app.today
        HStack(spacing: 20) {
            cost(app.state.isBusy ? "Current session" : "Last session",
                 app.state.isBusy ? app.currentCost : (app.records.first?.total ?? 0),
                 detail: app.state.isBusy ? app.status : app.records.first?.kind.rawValue.capitalized ?? "No sessions yet")
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("Today").fontWeight(.medium)
                    Spacer()
                    Text("of " + UsageRecord.money(app.budget(app.preferences.dailyLimit))).font(.caption).foregroundStyle(.secondary)
                }
                Text(UsageRecord.money(daily.total, detailed: true)).font(.system(size: 23, weight: .medium, design: .rounded)).monospacedDigit()
                ProgressView(value: min(Double(daily.total) / Double(app.budget(app.preferences.dailyLimit)), 1))
                    .progressViewStyle(.linear).frame(height: 15)
            }.frame(maxWidth: .infinity)
            Divider()
            cost("This month", app.month.total, detail: "All OpenAI activity in Sightline")
        }.frame(height: 75).panel(padding: 18)
    }
    private func cost(_ title: String, _ amount: Int64, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).fontWeight(.medium)
            Text(UsageRecord.money(amount, detailed: true))
                .font(.system(size: 23, weight: .medium, design: .rounded)).monospacedDigit()
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ThreadsSection: View {
    var app: Coordinator
    var body: some View {
        let hub = app.hub
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("T3 Code").font(.headline)
                Spacer()
                if hub.connected {
                    Text(hub.projectName).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    SymbolButton("Refresh", "arrow.clockwise") { Task { await hub.refresh() } }
                }
            }
            Divider()
            if !hub.connected {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Connect a workspace")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Start and follow supervised coding threads by voice. Review requests before they run.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Set up T3 Code…") { app.openSettings(.threads) }
                }
            } else {
                if let message = hub.message { Text(message).foregroundStyle(.secondary).font(.caption) }
                if hub.unknownCount > 0 {
                    Label("Check T3 before repeating an unconfirmed request.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.caption)
                }
                if hub.threads.isEmpty { Text("No recent threads here.").foregroundStyle(.secondary) }
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(hub.threads) { thread in
                            HStack(spacing: 10) {
                                Image(systemName: thread.status == "waiting" ? "questionmark.bubble" : thread.isActive ? "arrow.triangle.2.circlepath" : "bubble.left")
                                    .foregroundStyle(thread.status == "waiting" ? .orange : Color.sea).frame(width: 18)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(thread.title).lineLimit(1).help(thread.title)
                                    Text("\(thread.alias)  ·  \(thread.label)").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let link = thread.link {
                                    SymbolButton("Open in T3 Code", "arrow.up.right") { NSWorkspace.shared.open(link) }
                                }
                            }
                        }
                    }
                }
                HStack {
                    if !hub.unread.isEmpty { Button("Mark \(hub.unread.count) read", action: hub.markRead) }
                    if hub.proposal != nil { Button("Review…") { app.open(.review) } }
                    if app.runtime.offline && app.state.allowsTools {
                        Button("Try a request") { (app.bridge as? SampleBridge)?.exampleTool() }
                    }
                }.controlSize(.small)
            }
        }
    }
}

private struct ActivitySection: View {
    var app: Coordinator
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Activity").font(.headline)
                Spacer()
                if app.showResult { Button("View dictation…") { app.open(.result) }.controlSize(.small) }
                else { Text("Since launch").font(.caption).foregroundStyle(.secondary) }
            }.frame(height: 22)
            Divider()
            if app.activity.isEmpty {
                Text("Use the controls above or the right-side shortcuts to begin.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(app.activity) { item in
                            HStack(spacing: 10) {
                                Image(systemName: item.icon).frame(width: 18).foregroundStyle(Color.sea)
                                Text(item.text).lineLimit(1)
                                Spacer()
                                Text(item.time, style: .time).monospacedDigit().foregroundStyle(.secondary).font(.caption)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct HistoryView: View {
    var app: Coordinator
    var body: some View {
        VStack(spacing: 16) {
            UsageStrip(app: app)
            HStack(spacing: 15) {
                ForEach(["Live", "Dictation", "Router & cleanup"], id: \.self) { label in
                    let total = app.month
                    let amount = label == "Live" ? total.live : (label == "Dictation" ? total.dictation : total.backend)
                    Text(label).foregroundStyle(.secondary) + Text("  \(UsageRecord.money(amount, detailed: true))").fontWeight(.semibold)
                }
                Spacer()
                Text("This month").font(.caption).foregroundStyle(.secondary)
            }.monospacedDigit()
            Table(app.currentRecords) {
                TableColumn("Started") { row in Text(row.date.formatted(date: .abbreviated, time: .shortened)) }
                    .width(min: 160, ideal: 190)
                TableColumn("Session") { row in Text(row.kind == .live ? "Live · \(row.router.label)" : "Dictation") }
                TableColumn("Duration") { row in Text(elapsed(row.seconds)).monospacedDigit() }
                TableColumn("Media") { row in Text(UsageRecord.money(row.service, detailed: true)) }
                TableColumn("Backend") { row in Text(UsageRecord.money(row.backend, detailed: true)) }
                TableColumn("Total") { row in Text((row.estimated ? "~" : "") + UsageRecord.money(row.total, detailed: true)) }
            }
            .overlay { if app.currentRecords.isEmpty { Text("No sessions yet").foregroundStyle(.secondary) } }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            Text("~ indicates a duration estimate or missing final usage. Backend includes routing and optional dictation cleanup.")
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
