@preconcurrency import CoreFoundation
import AppKit
import AVFoundation
import Carbon.HIToolbox
import IOKit.hidsystem
import SightlineCore

struct Permissions {
    var microphone = false
    var shortcuts = false
    var insertion = false
    var screen = false

    static func current() -> Self {
        .init(microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              shortcuts: CGPreflightListenEventAccess(), insertion: AXIsProcessTrusted(),
              screen: CGPreflightScreenCaptureAccess())
    }

    enum Pane: String {
        case microphone = "Privacy_Microphone"
        case shortcuts = "Privacy_ListenEvent"
        case insertion = "Privacy_Accessibility"
        case screen = "Privacy_ScreenCapture"
        @MainActor func request() async {
            switch self {
            case .microphone:
                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                    return
                }
            case .shortcuts:
                if CGRequestListenEventAccess() { return }
            case .screen:
                if CGRequestScreenCaptureAccess() { return }
            case .insertion:
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                if AXIsProcessTrustedWithOptions(options as CFDictionary) { return }
            }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(rawValue)") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

extension GestureMachine {
    /// Device-specific flags distinguish left and right, including mixed chords.
    static func modifier(code: UInt16, flags: CGEventFlags) -> Event {
        guard let key = Key(rawValue: code) else { return .chord }
        let allowed: CGEventFlags = key == .command ? .maskCommand : .maskControl
        let right = UInt64(key == .command ? NX_DEVICERCMDKEYMASK : NX_DEVICERCTLKEYMASK)
        let left = UInt64(key == .command ? NX_DEVICELCMDKEYMASK : NX_DEVICELCTLKEYMASK)
        let other = CGEventFlags([.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn])
            .subtracting(allowed)
        guard flags.intersection(other).isEmpty, flags.rawValue & left == 0 else { return .chord }
        if flags.rawValue & right != 0 || flags.contains(allowed) { return .down(key) }
        return .up(key)
    }
}

/// One run loop per installation. A late event from a disabled or replaced
/// monitor cannot operate a new session. No typed text leaves the callback.
final class Hotkeys: @unchecked Sendable {
    var onAction: @MainActor (GestureMachine.Action) -> Void = { _ in }
    var onEscape: @MainActor () -> Void = {}
    var onDisabled: @MainActor () -> Void = {}
    @MainActor private var monitor: Monitor?
    private let lock = NSLock()
    private var mode = DictationGesture.hybrid
    var gesture: DictationGesture {
        get { lock.withLock { mode } }
        set { lock.withLock { mode = newValue } }
    }
    @MainActor var installed: Bool { monitor != nil }

    @MainActor func install() {
        guard monitor == nil, CGPreflightListenEventAccess() else { return }
        let fresh = Monitor(owner: self)
        guard fresh.start() else { onDisabled(); return }
        monitor = fresh
    }

    @MainActor func uninstall() {
        let previous = monitor
        monitor = nil
        previous?.stop()
    }

    @MainActor func reset() { monitor?.reset() }

    static func bareEscape(code: Int64, flags: CGEventFlags) -> Bool {
        code == kVK_Escape &&
            flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]).isEmpty
    }

    private final class Monitor: @unchecked Sendable {
        private weak var owner: Hotkeys?
        private let lock = NSLock()
        private var loop: CFRunLoop?
        private var port: CFMachPort?
        private var recognizer = GestureMachine()
        private var holdTimer: Timer?
        private var watchdog: Timer?

        init(owner: Hotkeys) { self.owner = owner }

        func start() -> Bool {
            let kinds: [CGEventType] = [.flagsChanged, .keyDown, .leftMouseDown,
                                        .rightMouseDown, .otherMouseDown, .scrollWheel]
            let mask = kinds.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
                options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, info in
                    if let info {
                        Unmanaged<Monitor>.fromOpaque(info).takeUnretainedValue().receive(type, event)
                    }
                    return Unmanaged.passUnretained(event)
                }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
            port = tap
            Thread.detachNewThread { [self] in
                Thread.current.name = "Sightline shortcuts"
                let current = CFRunLoopGetCurrent()!
                lock.withLock { loop = current }
                guard CFMachPortIsValid(tap),
                      let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
                CFRunLoopAddSource(current, source, .commonModes)
                CGEvent.tapEnable(tap: tap, enable: true)
                if CFMachPortIsValid(tap) { CFRunLoopRun() }
                cancelTimers()
                lock.withLock { loop = nil }
                dispatch { $0.onDisabled() }
            }
            return true
        }

        func stop() {
            if let port { CFMachPortInvalidate(port) }
            if let current = lock.withLock({ loop }) { CFRunLoopStop(current) }
        }

        func reset() {
            guard let current = lock.withLock({ loop }) else { return }
            CFRunLoopPerformBlock(current, CFRunLoopMode.commonModes.rawValue) { [weak self] in self?.feed(.reset) }
            CFRunLoopWakeUp(current)
        }

        private func dispatch(_ action: @escaping @MainActor (Hotkeys) -> Void) {
            DispatchQueue.main.async { [weak self] in
                guard let self, let owner = self.owner, owner.monitor === self else { return }
                action(owner)
            }
        }

        private func receive(_ type: CGEventType, _ event: CGEvent) {
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                feed(.reset)
                if type == .tapDisabledByTimeout, let port, CFMachPortIsValid(port) {
                    CGEvent.tapEnable(tap: port, enable: true)
                    if CGEvent.tapIsEnabled(tap: port) { return }
                }
                dispatch { $0.onDisabled() }
            } else if type == .flagsChanged {
                let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
                feed(GestureMachine.modifier(code: code, flags: event.flags))
            } else {
                feed(.chord)
                if type == .keyDown,
                   Hotkeys.bareEscape(code: event.getIntegerValueField(.keyboardEventKeycode), flags: event.flags) {
                    dispatch { $0.onEscape() }
                }
            }
        }

        private func cancelTimers() {
            holdTimer?.invalidate()
            watchdog?.invalidate()
            holdTimer = nil
            watchdog = nil
        }

        private func holdTick() {
            guard CGEventSource.keyState(.combinedSessionState, key: 54), !IsSecureEventInputEnabled() else {
                feed(.reset)
                return
            }
            feed(.tick)
        }

        private func feed(_ event: GestureMachine.Event) {
            if case .tick = event {} else { cancelTimers() }
            recognizer.mode = owner?.gesture ?? .hybrid
            let now = ProcessInfo.processInfo.systemUptime
            let action = recognizer.feed(event, at: now)
            if let delay = recognizer.timeUntilHold(at: now) {
                // Reschedule early firings using the remaining monotonic interval.
                holdTimer?.invalidate()
                holdTimer = Timer.scheduledTimer(withTimeInterval: delay + 0.005,
                                                  repeats: false) { [weak self] _ in self?.holdTick() }
            }
            if action == .beginHold {
                watchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    self?.holdTick()
                }
            } else if action == .abandonHold { cancelTimers() }
            if let action { dispatch { $0.onAction(action) } }
        }
    }
}

@MainActor
struct InsertionTarget {
    private let pid: pid_t
    private let field: AXUIElement
    private let range: CFTypeRef

    static var secureInput: Bool { IsSecureEventInputEnabled() }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private static func focused(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let object = value(app, kAXFocusedUIElementAttribute), CFGetTypeID(object) == AXUIElementGetTypeID() else { return nil }
        let element = object as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.15)
        guard let role = value(element, kAXRoleAttribute) as? String,
              [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role),
              (value(element, kAXSubroleAttribute) as? String) != kAXSecureTextFieldSubrole else { return nil }
        return element
    }

    static func capture() -> Self? {
        guard AXIsProcessTrusted(), !secureInput,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != getpid(), let field = focused(pid),
              let range = value(field, kAXSelectedTextRangeAttribute) else { return nil }
        return Self(pid: pid, field: field, range: range)
    }

    /// A failed or changed destination leaves the result available for manual copy.
    /// Never inject keystrokes, press Return, or overwrite the clipboard implicitly.
    func insert(_ text: String) -> Bool {
        guard !Self.secureInput, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let current = Self.focused(pid), CFEqual(field, current) else { return false }
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(current, kAXSelectedTextAttribute as CFString, &writable) == .success,
              writable.boolValue, let now = Self.value(current, kAXSelectedTextRangeAttribute), CFEqual(range, now),
              !Self.secureInput, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        return AXUIElementSetAttributeValue(current, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }
}
