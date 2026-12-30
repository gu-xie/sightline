import AppKit
import Observation
import SwiftUI
import SightlineCore

@main
struct SightlineApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppShell()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor final class AppShell: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private(set) var model: Coordinator!
    private var item: NSStatusItem?
    private let popover = NSPopover()
    private var windows: [Destination: NSWindow] = [:]
    private var pill: NSPanel?
    private var livePanel: NSPanel?
    private var notification: NSPanel?
    private var toastTimeout: Task<Void, Never>?
    private var proof: URL?
    private var menuSymbol: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--proof"), args.indices.contains(index + 1) {
            proof = URL(fileURLWithPath: args[index + 1], isDirectory: true)
        }
        let offline = args.contains("--demo") || proof != nil
        let location = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Sightline/usage.sqlite")
        let persistent = offline ? nil : location
        let stored = try? Ledger(url: persistent)
        guard let ledger = stored ?? (try? Ledger()) else {
            NSApp.terminate(nil)
            return
        }
        model = Coordinator(runtime: offline ? .demo() : .native(), ledger: ledger)
        if stored == nil || (!offline && location == nil) { model.storageFailed() }
        model.open = { [weak self] in self?.present($0) }
        model.close = { [weak self] in self?.dismiss($0) }
        model.toast = { [weak self] text, icon in self?.notify(text, icon: icon) }
        if !offline {
            model.updates.willShowUpdate = { [weak self] in
                self?.popover.performClose(nil)
                NSApp.activate()
            }
            model.updates.start { [weak self] in self?.model.canRestartForUpdate == true }
        }
        installMenus()
        if proof == nil {
            let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            status.button?.target = self
            status.button?.action = #selector(togglePopover)
            status.button?.imagePosition = .imageLeading
            item = status
            popover.behavior = .transient
            popover.animates = true
            popover.contentViewController = NSHostingController(rootView: MenuPanel(app: model, quit: { NSApp.terminate(nil) }))
            installObservers()
            observeStatus()
        }
        Task {
            await model.prepare()
            if let proof {
                do {
                    try await AppProof.run(model: model, directory: proof)
                    model.shutDown()
                    print("Sightline offline UI proof passed")
                    exit(0)
                } catch {
                    model.shutDown()
                    FileHandle.standardError.write(Data("Offline UI proof failed: \(error)\n".utf8))
                    exit(1)
                }
            } else if offline { present(.dashboard) }
        }
    }

    // An accessory app has no storyboard. Install standard responder-chain
    // actions so a key can be pasted into SecureField with Command-V.
    private func installMenus() {
        let menu = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            let result = NSMenu(title: title)
            menu.addItem(item)
            item.submenu = result
            return result
        }
        let application = submenu("Sightline")
        application.addItem(withTitle: "Settings…", action: #selector(openPreferences), keyEquivalent: ",").target = self
        application.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "").target = self
        application.addItem(.separator())
        application.addItem(withTitle: "Quit Sightline", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = submenu("File")
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = submenu("Edit")
        for (label, selector, key) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"),
                                       ("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
                                       ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(withTitle: label, action: NSSelectorFromString(selector), keyEquivalent: key)
        }
        NSApp.mainMenu = menu
    }

    @objc private func openPreferences() { present(.settings) }
    @objc private func checkForUpdates() { model.updates.check() }

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(checkForUpdates) {
            return model.updates.canCheck && model.canRestartForUpdate
        }
        return true
    }

    private func installObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(sleep(_:)), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(resume(_:)), name: name, object: nil)
        }
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(sleep(_:)), name: .init("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(resume(_:)), name: .init("com.apple.screenIsUnlocked"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(clearTestCapture),
                                               name: NSApplication.didResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshPermissions),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    private func reason(_ name: Notification.Name) -> Coordinator.PrivacyBlock {
        switch name {
        case NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification: return .sleep
        case NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification: return .display
        case NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification: return .session
        default: return .lock
        }
    }

    @objc private func sleep(_ event: Notification) { model.resetForSleep(reason(event.name)) }
    @objc private func resume(_ event: Notification) { model.wake(reason(event.name)) }
    @objc private func clearTestCapture() { model.checks?.clear() }
    @objc private func refreshPermissions() { model.checkPermissions() }

    private func observeStatus() {
        withObservationTracking {
            guard let button = item?.button else { return }
            let state = model.state
            let text: String
            let icon: String?
            if state.live != .off && state.dictation == .idle && !model.shouldStopForPrivacy {
                if livePanel == nil {
                    livePanel = hud(LivePill(app: model), size: LivePill.size, clickable: true)
                }
            } else {
                livePanel?.orderOut(nil)
                livePanel = nil
            }
            if let checks = model.checks {
                switch checks.mode {
                case .microphone: text = " Mic test"; icon = "mic"
                case .previewing: text = " Preview"; icon = "macwindow"
                default: text = " Test"; icon = "checkmark.circle"
                }
            } else if state.dictation != .idle {
                text = state.dictation == .listening ? " Dictating" : " Transcribing"
                icon = state.dictation == .listening ? "waveform" : "ellipsis.circle"
                if pill == nil {
                    pill = hud(RecordingPill(app: model), size: NSSize(width: 300, height: 56), clickable: true)
                }
            } else {
                pill?.orderOut(nil)
                pill = nil
                let charge = model.preferences.showCost && state.live != .off ?
                    " " + UsageRecord.money(model.currentCost) : ""
                switch state.live {
                case .off:
                    text = model.hub.unread.isEmpty ? "" : " \(model.hub.unread.count)"
                    icon = model.updates.hasUpdate ? "arrow.down.circle.fill" : nil
                case .connecting: text = " Connecting"; icon = "ellipsis.circle"
                case .closing: text = " Ending"; icon = "stop.circle"
                case .standby, .live:
                    text = (state.muted ? " Muted" : (state.live == .standby ? " Standby" : " Live")) + charge
                    icon = state.sharing ? "rectangle.inset.filled.and.person.filled" : (state.muted ? "mic.slash.fill" : "mic.fill")
                }
            }
            let updateHint = model.updates.hasUpdate && !state.isBusy ? " • " + model.updates.phase.title : ""
            let description = "Sightline • " + model.status + (state.sharing ? " • Sharing \(model.window?.appName ?? "window")" : "") + updateHint
            if button.image == nil || menuSymbol != icon || button.toolTip != description {
                menuSymbol = icon
                button.image = icon.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: description) } ?? SightlineBrand.menuIcon()
                button.toolTip = description
                button.setAccessibilityLabel(description)
            }
            let title = (model.runtime.offline ? " Demo" : "") + text
            if button.title != title { button.title = title }
            if model.hub.proposal == nil, windows[.review] != nil { dismiss(.review) }
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observeStatus() }
        }
    }

    @objc private func togglePopover() {
        guard let button = item?.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        model.checkPermissions()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func hud<Content: View>(_ content: Content, size: NSSize, clickable: Bool) -> NSPanel {
        let rect = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame ?? .zero
        let origin = NSPoint(x: rect.midX - size.width / 2, y: rect.minY + (clickable ? 42 : 118))
        let hud = NSPanel(contentRect: NSRect(origin: origin, size: size),
                          styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        hud.isFloatingPanel = true
        hud.hidesOnDeactivate = false
        hud.level = .statusBar
        hud.isOpaque = false
        hud.backgroundColor = .clear
        hud.hasShadow = false
        hud.ignoresMouseEvents = !clickable
        hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hud.contentView = NSHostingView(rootView: content.frame(width: size.width, height: size.height))
        hud.orderFrontRegardless()
        return hud
    }

    private func notify(_ text: String, icon: String) {
        guard proof == nil && !model.shouldStopForPrivacy else { return }
        notification?.orderOut(nil)
        toastTimeout?.cancel()
        notification = hud(Toast(text: text, icon: icon), size: NSSize(width: 380, height: 78), clickable: false)
        toastTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(icon == "exclamationmark.triangle.fill" ? 6 : 2.6))
            guard !Task.isCancelled else { return }
            self?.notification?.orderOut(nil)
            self?.notification = nil
        }
    }

    private func present(_ destination: Destination) {
        guard proof == nil else { return }
        popover.performClose(nil)
        if let existing = windows[destination] {
            NSApp.activate()
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let title: String
        let view: AnyView
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        switch destination {
        case .checks:
            guard let checks = model.checks else { return }
            title = "Local test"
            view = AnyView(ChecksPanel(app: model, checks: checks))
        case .settings:
            title = "Sightline"
            view = AnyView(SettingsView(app: model))
        case .dashboard:
            title = "Dashboard"
            view = AnyView(Dashboard(app: model))
            style.insert(.resizable)
        case .windows:
            title = "Share a window"
            view = AnyView(SharePicker(app: model))
        case .review:
            title = "T3 Code"
            view = AnyView(ReviewPanel(app: model))
        case .result:
            title = "Sightline"
            view = AnyView(ResultPanel(app: model))
        }
        let controller = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: controller)
        window.styleMask = style
        window.title = title
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        if destination == .dashboard {
            window.setContentSize(.init(width: 900, height: 700))
            window.contentMinSize = .init(width: 800, height: 626)
        } else { window.setContentSize(controller.view.fittingSize) }
        if destination == .review || destination == .result {
            window.level = .floating
            window.collectionBehavior.insert(.fullScreenAuxiliary)
        }
        windows[destination] = window
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func dismiss(_ destination: Destination) {
        windows[destination]?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let key = windows.first(where: { $0.value === window })?.key else { return }
        windows[key] = nil
        if key == .review { model.hub.resolve(false) }
        if key == .result { model.dismissResult() }
        if key == .checks { model.finishChecks() }
        if key == .windows { model.windowQueryID = UUID(); model.windowChoices = [] }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { present(.dashboard) }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.shutDown()
    }
}
