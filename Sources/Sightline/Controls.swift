import SwiftUI
import SightlineCore

extension Color {
    static let sea = Color(red: 0.02, green: 0.51, blue: 0.51)
    static let tide = Color(red: 0.36, green: 0.95, blue: 0.85)
    static let deep = Color(red: 0.028, green: 0.104, blue: 0.139)
    static let inset = Color(nsColor: .controlBackgroundColor)
    static let hairline = Color(nsColor: .separatorColor).opacity(0.6)
}

extension View {
    func panel(padding: CGFloat = 16, radius: CGFloat = 14) -> some View {
        self.padding(padding).background(.background, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(Color.hairline, lineWidth: 0.7))
    }
}

func elapsed(_ seconds: Double) -> String {
    let whole = max(Int(seconds), 0)
    return whole < 3600 ? String(format: "%02d:%02d", whole / 60, whole % 60)
        : String(format: "%d:%02d:%02d", whole / 3600, whole % 3600 / 60, whole % 60)
}

struct KeyCap: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.12), lineWidth: 0.6))
            .fixedSize()
    }
}

struct DotLabel: View {
    let label: String
    var color: Color
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).font(.system(size: 12, weight: .medium))
        }.fixedSize()
    }
}

struct SymbolButton: View {
    let title: String
    let symbol: String
    let action: () -> Void
    init(_ title: String, _ symbol: String, _ action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.action = action
    }
    var body: some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 22, height: 22) }
            .buttonStyle(.borderless).help(title).accessibilityLabel(title)
    }
}

struct ModeButton: View {
    let icon: String
    let name: String
    let key: String
    var destructive = false
    var action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).imageScale(.large)
                    .foregroundStyle(destructive ? Color.red : Color.sea).frame(width: 22)
                Text(name).fontWeight(.medium)
                Spacer()
                KeyCap(text: key)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(.primary.opacity(hovering ? 0.07 : 0.001), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }.accessibilityLabel("\(name), \(key)")
    }
}

struct OfflineBadge: View {
    var body: some View {
        Label("Offline demo", systemImage: "network.slash").font(.caption.weight(.medium))
            .foregroundStyle(.secondary).padding(.horizontal, 9).padding(.vertical, 4)
            .background(.primary.opacity(0.055), in: Capsule()).help("No microphone, capture or network requests")
    }
}

struct Notice: View {
    var app: Coordinator
    var body: some View {
        if let text = app.issue {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                if let problem = app.requestProblem {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(problem.title).font(.callout.weight(.semibold))
                        Text(problem.guidance).font(.system(size: 12))
                        HStack(spacing: 12) {
                            if problem.rejectedTools && !app.state.isBusy && !app.hub.tools.isEmpty {
                                Button("Start without T3", action: app.startWithoutThreadTools)
                                    .help("Start one Live session without T3 tools. Your backend stays the same.")
                            }
                            Button("Copy details", action: app.copyRequestDetails)
                                .help("Copy the request ID and technical details. Audio, transcripts and API keys are excluded.")
                                .accessibilityIdentifier("request.copy")
                        }.buttonStyle(.link).font(.callout)
                    }.fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                SymbolButton("Dismiss", "xmark") { app.issue = nil }
            }
            .padding(10).background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        } else if let note = app.statusNote {
            HStack {
                Image(systemName: "info.circle").foregroundStyle(Color.sea)
                Text(note).font(.callout)
                Spacer(minLength: 0)
                SymbolButton("Dismiss", "xmark") { app.statusNote = nil }
            }
        }
    }
}

struct WindowControl: View {
    var app: Coordinator
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: app.state.sharing ? "macwindow" : "macwindow.badge.plus")
                .frame(width: 20).foregroundStyle(app.state.sharing ? Color.sea : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                if let source = app.window {
                    Text(source.appName).fontWeight(.medium).lineLimit(1)
                    Text(source.title.isEmpty ? "Selected window" : source.title)
                        .lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Audio only").fontWeight(.medium)
                    Text("No window shared").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if app.state.sharing || app.state.screenStarting {
                Button("Pause", action: app.pauseScreen)
            } else if app.window != nil {
                if app.state.live.connected { Button("Share", action: app.startScreen) }
                SymbolButton("Clear selection", "xmark.circle") { app.window = nil }
            } else {
                Button(app.state.live.connected ? "Share window…" : "Choose window…", action: app.chooseWindow)
            }
        }
        .disabled(app.state.dictation != .idle || [.connecting, .closing].contains(app.state.live))
        .controlSize(.small)
    }
}

struct MenuPanel: View {
    var app: Coordinator
    var quit: () -> Void
    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(nsImage: SightlineBrand.mark(size: 27))
                Text("Sightline").font(.system(size: 15, weight: .semibold))
                Spacer()
                if app.runtime.offline { OfflineBadge() }
                else { DotLabel(label: app.status, color: app.state.isBusy || app.requestProblem != nil ? .orange : .secondary) }
            }.padding(.horizontal, 5)
            Notice(app: app)
            if app.checks != nil {
                Button("End local test", action: app.finishChecks)
            }
            if (!app.hasKey || !app.permissions.microphone) && app.issue == nil {
                Button("Finish setup in Settings") { app.open(.settings) }.buttonStyle(.link)
            }
            VStack(spacing: 0) {
                ModeButton(icon: app.state.dictation == .idle ? "waveform" : "stop.fill",
                           name: app.state.dictation == .idle ? "Dictate" :
                            (app.state.dictation == .listening ? "Finish dictation" : "Cancel transcription"),
                           key: "Right ⌘", destructive: app.state.dictation != .idle, action: app.toggleDictation)
                    .disabled([.connecting,.closing].contains(app.state.live))
                ModeButton(icon: app.state.live == .off ? "circle.dashed.inset.filled" : "stop.circle.fill",
                           name: app.liveLabel, key: "Right ⌃", destructive: app.state.live != .off, action: app.toggleLive)
                    .disabled(app.state.live == .closing || (app.state.live == .off && app.state.dictation != .idle))
            }
            Divider()
            VStack(spacing: 12) {
                WindowControl(app: app)
                if app.state.live.connected {
                    HStack {
                        Label(app.liveTitle,
                              systemImage: app.state.allowsLiveInput ? "mic" : "mic.slash")
                        Spacer()
                        Button(app.state.muted ? "Unmute" : "Mute", action: app.toggleMute).controlSize(.small)
                            .disabled(app.state.dictation != .idle)
                    }
                    HStack {
                        Text(app.liveRouter.displayName)
                        Spacer()
                        LiveLevel(app: app)
                    }.font(.caption).foregroundStyle(.secondary)
                }
                if app.hasShared && !app.state.sharing {
                    Text("Sharing paused. Earlier images remain in this conversation.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if app.hub.proposal != nil {
                    Button("Review T3 request…") { app.open(.review) }.buttonStyle(.borderedProminent)
                } else if app.hub.connected {
                    Button { app.open(.dashboard) } label: {
                        HStack {
                            Image(systemName: "bubble.left.and.bubble.right")
                            Text("T3 Code")
                            Spacer()
                            Text(app.state.live.connected && app.liveTools.isEmpty ? "Off for this session" :
                                 app.hub.unread.isEmpty ? app.hub.projectName : "\(app.hub.unread.count) updates")
                                .lineLimit(1).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption2)
                        }
                    }.buttonStyle(.plain)
                }
                HStack {
                    Text(app.state.isBusy ? "Current estimate" : "Today’s estimate").foregroundStyle(.secondary)
                    Spacer()
                    Text(UsageRecord.money(app.state.isBusy ? app.currentCost : app.today.total, detailed: true))
                        .font(.system(.body, design: .rounded, weight: .semibold)).monospacedDigit()
                }
            }.padding(.horizontal, 7)
            Divider()
            if app.updates.enabled {
                Button(action: app.updates.check) {
                    HStack(spacing: 7) {
                        Image(systemName: app.updates.hasUpdate ? "arrow.down.circle.fill" : "arrow.triangle.2.circlepath")
                            .foregroundStyle(app.updates.hasUpdate ? Color.sea : Color.secondary)
                        Text(app.updates.menuTitle)
                        Spacer()
                        if app.updates.phase == .checking { ProgressView().controlSize(.mini) }
                        else if app.updates.hasUpdate { Image(systemName: "chevron.right").font(.caption) }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.horizontal, 7)
                .disabled(!app.updates.canCheck || !app.canRestartForUpdate)
                .accessibilityIdentifier("updates.menu")
            }
            HStack {
                Button("Dashboard") { app.open(.dashboard) }.buttonStyle(.plain)
                Spacer()
                if app.showResult { SymbolButton("View dictation", "doc.on.clipboard") { app.open(.result) } }
                SymbolButton("Settings", "gearshape") { app.open(.settings) }
                SymbolButton("Quit Sightline", "power", quit)
            }.padding(.horizontal, 7)
        }.padding(14).frame(width: 328).tint(.sea)
    }
}

struct LiveLevel: View {
    var app: Coordinator
    var body: some View {
        let peak = app.state.allowsLiveInput ? app.liveLevel : 0
        HStack(spacing: 3) {
            ForEach(0..<7) { index in
                Capsule()
                    .frame(width: 3, height: 4 + (22 - abs(CGFloat(index) - 3) * 4) * sqrt(peak))
            }
        }.frame(width: 39, height: 26)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Microphone input")
            .accessibilityValue("\(Int(peak * 100)) percent")
    }
}

/// Persistent and non-activating. No transcript, project or window text is
/// drawn over the foreground application.
struct LivePill: View {
    static let size = CGSize(width: 406, height: 68)
    var app: Coordinator

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if !app.state.live.connected || (app.livePhase == .startingMic && !app.state.muted) {
                    ProgressView().controlSize(.small)
                } else if app.state.muted {
                    Image(systemName: "mic.slash.fill")
                } else {
                    LiveLevel(app: app)
                }
            }.frame(width: 40).foregroundStyle(Color.tide)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(app.liveTitle).font(.system(size: 13, weight: .semibold))
                    if app.state.sharing { Image(systemName: "macwindow").accessibilityLabel("Sharing a window") }
                }
                Text(app.liveHint).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.79))
            }
            .lineLimit(1).minimumScaleFactor(0.85)
            .frame(maxWidth: .infinity, alignment: .leading)
            if app.state.live.connected {
                SymbolButton(app.state.muted ? "Unmute" : "Mute", app.state.muted ? "mic.slash" : "mic", app.toggleMute)
            }
            if app.state.live != .closing {
                Button(action: app.toggleLive) {
                    Image(systemName: app.state.live == .connecting ? "xmark.circle.fill" : "stop.circle.fill")
                        .font(.system(size: 25)).foregroundStyle(Color.tide)
                }.buttonStyle(.plain).accessibilityLabel(app.liveLabel).help(app.liveLabel)
            }
        }
        .padding(.horizontal, 18).frame(width: Self.size.width - 4, height: 60)
        .foregroundStyle(.white).background(Color.deep.opacity(0.97), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.16)))
        .environment(\.colorScheme, .dark)
    }
}

struct RecordingPill: View {
    var app: Coordinator
    var body: some View {
        HStack(spacing: 12) {
            if app.state.dictation == .listening {
                HStack(spacing: 3) {
                    ForEach(0..<7) { index in
                        Capsule().fill(Color.tide).frame(width: 3, height: 5 + (23 - abs(CGFloat(index) - 3) * 5) * app.speakerLevel)
                    }
                }
                Text("Listening").fontWeight(.medium)
                Text(elapsed(app.recordingSeconds)).monospacedDigit().foregroundStyle(.white.opacity(0.7))
                Button(action: app.finishDictation) { Image(systemName: "stop.circle.fill").font(.title2) }
                    .buttonStyle(.plain).help("Finish dictation")
            } else {
                ProgressView().controlSize(.small)
                Text("Transcribing").fontWeight(.medium)
            }
            Button(action: { app.cancelDictation() }) { Image(systemName: "xmark") }
                .buttonStyle(.plain).help("Cancel")
        }
        .padding(.horizontal, 18).frame(height: 50)
        .foregroundStyle(.white).background(Color.deep.opacity(0.97), in: Capsule())
        .environment(\.colorScheme, .dark)
    }
}
