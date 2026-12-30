import AppKit
import SwiftUI
import SightlineCore

/// Exercise the production coordinator and views in an isolated, permission-free
/// environment. Rasterize just the app's own views, never the user's desktop.
@MainActor enum AppProof {
    enum Problem: Error { case online, invalidState(String), renderingFailed }

    static func run(model: Coordinator, directory: URL) async throws {
        guard model.runtime.offline else { throw Problem.online }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let surface = ProofSurface()
        let video = CommandLine.arguments.contains("--frames")
        var index = 0
        var panel: Destination?
        model.open = { panel = $0 }
        model.close = { if panel == $0 { panel = nil } }
        func capture(_ name: String, cycles: Int) async throws {
            try surface.write(directory.appendingPathComponent(name + ".png"))
            if video {
                for _ in 0..<cycles {
                    let url = directory.appendingPathComponent(String(format: "frame-%04d.png", index))
                    try surface.write(url)
                    index += 1
                    try await Task.sleep(for: .milliseconds(75))
                }
            }
        }
        func frame(_ name: String, cycles: Int = 8) async throws {
            surface.display(dashboard(model, panel: panel), size: .init(width: 900, height: 700))
            try await Task.sleep(for: .milliseconds(70))
            try await capture(name, cycles: cycles)
        }
        for section in SettingsSection.allCases {
            model.settingsSection = section
            if section == .live { model.preferences.router = .astra }
            surface.display(AnyView(SettingsView(app: model).id(section)),
                            size: NSSize(width: 590, height: 590))
            try await Task.sleep(for: .milliseconds(65))
            try surface.write(directory.appendingPathComponent("settings-\(section.rawValue).png"))
        }
        try surface.click("Turn off automatic checks", x: 533, y: 281)
        try await wait { !model.updates.checks }
        try await capture("updates-manual", cycles: 8)
        try surface.click("Turn on automatic checks", x: 533, y: 281)
        try await wait { model.updates.checks }
        try surface.click("Notify without downloading", x: 533, y: 328)
        try await wait { !model.updates.downloads }
        try await capture("updates-notify", cycles: 8)
        try surface.click("Install on quit", x: 533, y: 328)
        try await wait { model.updates.downloads }
        model.updates.preview(.idle) { [weak model] in model?.canRestartForUpdate == true }
        try await Task.sleep(for: .milliseconds(100))
        try surface.click("Check now", x: 510, y: 140)
        try await wait { model.updates.phase == .current }
        try await capture("updates-current", cycles: 9)
        model.updates.preview(.ready("0.2.0")) { [weak model] in model?.canRestartForUpdate == true }
        try await Task.sleep(for: .milliseconds(100))
        try await capture("updates-ready", cycles: 10)
        surface.display(AnyView(MenuPanel(app: model, quit: {}).background(Color(nsColor: .windowBackgroundColor))),
                        size: NSSize(width: 328, height: 320))
        try await Task.sleep(for: .milliseconds(80))
        try surface.write(directory.appendingPathComponent("menu-update.png"))
        model.updates.preview(.current) { [weak model] in model?.canRestartForUpdate == true }
        let savedActivity = model.activity
        await model.hub.select("")
        let rejected = OpenAIRejection(operation: .live(.sol), status: 400,
                                      payload: Data(#"{"error":{"code":"invalid_function_parameters","param":"tools[0].parameters"}}"#.utf8),
                                      requestID: nil, clientID: UUID(), mayCorrect: false)
        model.showRejection(rejected)
        surface.display(AnyView(MenuPanel(app: model, quit: {}).background(Color(nsColor: .windowBackgroundColor))),
                        size: NSSize(width: 328, height: 430))
        try await Task.sleep(for: .milliseconds(100))
        try await capture("live-rejection", cycles: 20)
        let originalToast = model.toast
        var simulatedCopy = false
        model.toast = { text, _ in simulatedCopy = text == "Simulated copy" }
        try surface.click("Copy safe details", x: 185, y: 129)
        try await wait { simulatedCopy }
        model.toast = originalToast
        try surface.click("Dismiss rejection", x: 293, y: 74)
        try await wait { model.issue == nil && model.requestProblem == nil }
        model.activity = savedActivity
        await model.hub.select(model.preferences.project)
        model.beginChecks()
        guard let checks = model.checks else { throw Problem.invalidState("local test") }
        model.handle(.toggleLive)
        model.handle(.toggleDictation)
        checks.testMic(live: true)
        try await wait { checks.level > 0 }
        surface.display(AnyView(ChecksPanel(app: model, checks: checks)), size: .init(width: 500, height: 520))
        try await Task.sleep(for: .milliseconds(70))
        try surface.write(directory.appendingPathComponent("local-checks.png"))
        checks.loadWindows()
        try await wait { !checks.windows.isEmpty }
        guard let first = checks.windows.first else { throw Problem.invalidState("missing preview") }
        checks.preview(first)
        try await wait { checks.snapshot != nil }
        model.finishChecks()
        guard checks.snapshot == nil, model.bridge == nil, !model.state.isBusy, model.currentCost == 0
            else { throw Problem.invalidState("checkup started a session") }
        try await frame("01-ready")
        try surface.click("Start Live", x: 795, y: 123)
        try await wait { model.state.live != .off }
        try await frame("02-connecting", cycles: 3)
        try await wait { model.state.live == .live }
        guard let voice = model.bridge as? SampleBridge, model.liveRouter == .astra else {
            throw Problem.invalidState("Astra routing")
        }
        try await frame("03-live")
        voice.emit(["type": "session.input_transcript.delta", "delta": "What is a creek?"])
        voice.emit(["type": "response.event", "delegation_id": "demo",
                    "event": ["type": "response.created", "response": ["id": "answer"]] as JSONObject])
        try await wait { model.livePhase == .thinking }
        try await frame("03-thinking")
        voice.emit(["type": "response.event", "delegation_id": "demo",
                    "event": ["type": "response.completed", "response": [
                        "id": "answer", "status": "completed", "usage": ["input_tokens": 120, "output_tokens": 18]
                    ] as JSONObject] as JSONObject])
        voice.emit(["type": "session.output_transcript.delta", "delta": " A creek is a small stream."])
        voice.onAudio?(Data(repeating: 9, count: 960))
        try await frame("03-speaking")
        try surface.click("Share window", x: 788, y: 165)
        try await wait { !model.windowChoices.isEmpty }
        try await frame("04-picker")
        try surface.click("Share", x: 632, y: 311)
        try await wait { model.state.sharing }
        try await frame("05-sharing")
        try surface.click("Mute from Live panel", x: 580, y: 626)
        try await wait { model.state.muted && model.state.sharing }
        try await frame("05-muted", cycles: 6)
        try surface.click("Unmute", x: 703, y: 163)
        try await wait { !model.state.muted && model.state.sharing }
        surface.display(AnyView(MenuPanel(app: model, quit: {}).background(Color(nsColor: .windowBackgroundColor))),
                        size: NSSize(width: 328, height: 404))
        try await Task.sleep(for: .milliseconds(70))
        try surface.write(directory.appendingPathComponent("menu.png"))
        try await frame("05-unmuted", cycles: 3)
        try surface.click("Dictate", x: 678, y: 123)
        try await wait { model.recordingSeconds > 0.14 }
        guard !model.state.allowsLiveInput && !model.state.sharing else { throw Problem.invalidState("dictation") }
        try await frame("06-dictating", cycles: 12)
        try surface.click("Finish", x: 678, y: 123)
        try await wait { model.state.dictation == .transcribing }
        try await frame("07-transcribing", cycles: 3)
        try await wait { model.showResult }
        try await frame("08-result", cycles: 12)
        try surface.click("Simulate copy", x: 610, y: 450)
        try await wait { !model.showResult && panel == nil }
        guard model.state.allowsLiveInput, !model.state.sharing,
              let bridge = model.bridge as? SampleBridge else { throw Problem.invalidState("resume") }
        try await frame("08-resumed", cycles: 5)
        try surface.click("Try a request", x: 76, y: 625)
        try await wait { model.hub.proposal != nil }
        try await frame("09-review", cycles: 14)
        try surface.click("Confirm thread", x: 655, y: 493)
        try await wait { model.hub.operations.first?.stage == .watching }
        try await frame("10-thread", cycles: 6)
        bridge.emit(["type": "session.paused"])
        try await wait { model.hub.unread.count == 1 }
        try await frame("11-standby")
        bridge.emit(["type":"session.resumed"])
        try surface.click("Stop Live from panel", x: 618, y: 626)
        try await wait { model.state.live == .off }
        guard !bridge.open && !model.micActive && model.records.count == 2 else {
            throw Problem.invalidState("stop")
        }
        try await frame("12-stopped", cycles: 8)
        try surface.click("History", x: 801, y: 38)
        try await Task.sleep(for: .milliseconds(220))
        try await capture("13-history", cycles: 12)
        surface.display(AnyView(Dashboard(app: model).environment(\.colorScheme, .dark)),
                        size: NSSize(width: 800, height: 626), dark: true)
        try await Task.sleep(for: .milliseconds(100))
        try surface.write(directory.appendingPathComponent("compact-dark.png"))
    }

    private static func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        if !condition() { throw Problem.invalidState("timeout") }
    }

    private static func dashboard(_ model: Coordinator, panel: Destination?) -> AnyView {
        AnyView(ZStack {
            Dashboard(app: model)
            if panel != nil {
                Color.black.opacity(0.15)
                Group {
                    switch panel {
                    case .windows: SharePicker(app: model)
                    case .review: ReviewPanel(app: model)
                    case .result: ResultPanel(app: model)
                    default: EmptyView()
                    }
                }.background(Color(nsColor: .windowBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 16)).shadow(radius: 15, y: 6)
            }
            if model.state.dictation != .idle {
                VStack { Spacer(); RecordingPill(app: model).padding(.bottom, 44) }
            } else if model.state.live != .off && panel == nil {
                VStack { Spacer(); LivePill(app: model).padding(.bottom, 44) }
            }
        })
    }

    @MainActor private final class ProofSurface {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: .borderless, backing: .buffered, defer: false)
        var view = NSHostingView(rootView: AnyView(EmptyView()))
        func display(_ content: AnyView, size: NSSize, dark: Bool = false) {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.setContentSize(size)
            window.alphaValue = 0
            window.setFrameOrigin(NSPoint(x: -24576, y: -24576))
            window.orderBack(nil)
            window.makeKey()
            view = NSHostingView(rootView: AnyView(content.environment(\.colorScheme, dark ? .dark : .light)))
            view.sizingOptions = []
            view.frame = NSRect(origin: .zero, size: size)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            window.display()
        }
        /// Inject into our own NSApplication queue. Never post system events,
        /// move the user's cursor, or target a window belonging to another app.
        func click(_ label: String, x: CGFloat, y: CGFloat) throws {
            print("Offline control: " + label)
            let point = NSPoint(x: x, y: view.bounds.height - y)
            let time = ProcessInfo.processInfo.systemUptime
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point,
                    modifierFlags: [], timestamp: time, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1.0) else {
                    throw Problem.invalidState("Missing click")
                }
                NSApp.postEvent(event, atStart: false)
            }
        }

        func write(_ url: URL) throws {
            try autoreleasepool {
                view.layoutSubtreeIfNeeded()
                let size = view.bounds.size
                guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
                else { throw Problem.renderingFailed }
                rep.size = size
                view.cacheDisplay(in: view.bounds, to: rep)
                guard let png = rep.representation(using: .png, properties: [:]) else { throw Problem.renderingFailed }
                try png.write(to: url, options: .withoutOverwriting)
            }
        }
    }
}
