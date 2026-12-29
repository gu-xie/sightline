import Foundation

public enum LivePhase: String, Codable {
    case off, connecting, standby, live, closing
    public var connected: Bool { self == .standby || self == .live }
    public var title: String {
        switch self {
        case .off: return "Ready"
        case .connecting: return "Connecting"
        case .standby: return "Standby"
        case .live: return "Live"
        case .closing: return "Finishing"
        }
    }
}

public enum DictationPhase: String {
    case idle, listening, transcribing
}

/// Pure authorization state for all asynchronous producers. A callback must
/// present the epoch issued when it started, even if the new mode looks equal.
public struct SessionState: Equatable {
    public private(set) var live: LivePhase = .off
    public private(set) var dictation: DictationPhase = .idle
    public private(set) var liveEpoch: UInt64 = 0
    public private(set) var dictationEpoch: UInt64 = 0
    public private(set) var screenEpoch: UInt64 = 0
    public private(set) var muted = false
    public private(set) var sharing = false
    public private(set) var screenStarting = false

    public init() {}
    public var allowsLiveInput: Bool { live.connected && !muted && dictation == .idle }
    public var allowsPlayback: Bool { live.connected && dictation == .idle }
    public var allowsVideo: Bool { live.connected && sharing && dictation == .idle }
    public var allowsTools: Bool { live == .live && dictation == .idle && !muted }
    public var needsMic: Bool { live.connected || dictation == .listening }
    public var isBusy: Bool { live != .off || dictation != .idle }

    @discardableResult public mutating func startLive() -> UInt64? {
        guard live == .off, dictation == .idle else { return nil }
        liveEpoch &+= 1
        live = .connecting
        muted = false
        return liveEpoch
    }

    public mutating func connected(_ epoch: UInt64, standby: Bool) {
        guard epoch == liveEpoch, live == .connecting else { return }
        live = standby ? .standby : .live
    }

    public mutating func setStandby(_ standby: Bool, epoch: UInt64) {
        guard epoch == liveEpoch, live.connected else { return }
        live = standby ? .standby : .live
    }

    public mutating func toggleMute() {
        if live.connected && dictation == .idle { muted.toggle() }
    }

    @discardableResult public mutating func beginShare() -> UInt64? {
        guard live.connected && dictation == .idle && !sharing && !screenStarting else { return nil }
        screenEpoch &+= 1
        screenStarting = true
        return screenEpoch
    }

    public mutating func screenReady(_ epoch: UInt64) {
        guard screenEpoch == epoch, screenStarting, live.connected, dictation == .idle else { return }
        sharing = true
        screenStarting = false
    }

    public mutating func pauseVideo() {
        screenEpoch &+= 1
        sharing = false
        screenStarting = false
    }

    @discardableResult public mutating func stopLive() -> Bool {
        guard live != .off, live != .closing else { return false }
        live = .closing
        muted = true
        pauseVideo()
        return true
    }

    public mutating func closed(_ epoch: UInt64) {
        guard liveEpoch == epoch, live == .closing else { return }
        live = .off
        muted = false
    }

    @discardableResult public mutating func startDictation() -> UInt64? {
        guard dictation == .idle && live != .connecting && live != .closing else { return nil }
        dictationEpoch &+= 1
        dictation = .listening
        // Pasting can put private text in the shared window. Require explicit re-share.
        pauseVideo()
        return dictationEpoch
    }

    public mutating func transcribe(_ epoch: UInt64) {
        if dictationEpoch == epoch && dictation == .listening { dictation = .transcribing }
    }

    public mutating func clearDictation(_ epoch: UInt64) {
        guard dictationEpoch == epoch else { return }
        dictation = .idle
        dictationEpoch &+= 1
    }
}
