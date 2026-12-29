import Foundation

public enum DictationGesture: String, CaseIterable, Codable {
    case hybrid, toggle, hold
    public var label: String {
        switch self {
        case .hybrid: return "Tap or hold"
        case .toggle: return "Tap to toggle"
        case .hold: return "Hold to dictate"
        }
    }
}

/// A passive recognizer. No key text or keystroke history is collected.
/// Times are monotonic seconds. A hold begins only after the chord guard.
public struct GestureMachine {
    public enum Key: UInt16 { case command = 54, control = 62 }
    public enum Event {
        case down(Key), up(Key), chord, reset, tick
    }
    public enum Action: Equatable {
        case toggleLive, toggleDictation, beginHold, endHold, abandonHold
    }
    private struct Candidate {
        var key: Key
        var start: Double
        var recording = false
    }
    public var mode: DictationGesture
    private var candidate: Candidate?
    public static let holdThreshold = 0.30
    public static let maxTap = 0.40
    public init(mode: DictationGesture = .hybrid) { self.mode = mode }

    public func timeUntilHold(at now: Double) -> Double? {
        guard let candidate, candidate.key == .command, mode != .toggle, !candidate.recording else { return nil }
        return max(0, Self.holdThreshold - (now - candidate.start))
    }

    public mutating func feed(_ event: Event, at now: Double) -> Action? {
        switch event {
        case .down(let key):
            guard candidate == nil else { return reset() }
            candidate = Candidate(key: key, start: now)
            return nil
        case .tick:
            guard let c = candidate, now >= c.start else { return reset() }
            if now - c.start >= 300 { return reset() }
            guard c.key == .command, mode != .toggle, !c.recording,
                  now - c.start >= Self.holdThreshold else { return nil }
            candidate?.recording = true
            return .beginHold
        case .up(let key):
            guard let c = candidate, c.key == key, now >= c.start else { return reset() }
            candidate = nil
            let elapsed = now - c.start
            if key == .control { return elapsed <= Self.maxTap ? .toggleLive : nil }
            if c.recording { return .endHold }
            return mode != .hold && elapsed <= Self.maxTap ? .toggleDictation : nil
        case .chord, .reset: return reset()
        }
    }
    private mutating func reset() -> Action? {
        defer { candidate = nil }
        return candidate?.recording == true ? .abandonHold : nil
    }
}
