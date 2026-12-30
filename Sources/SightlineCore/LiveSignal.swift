import Foundation

/// Transient evidence for the Live controls. Only timings, counts and audio levels
/// enter this type. A moving microphone meter alone does not prove recognition.
public struct LiveSignal {
    public enum Phase: Equatable {
        case startingMic, listening, heard, thinking, replying, speaking
        case missingInput, quietInput, unrecognized, waiting, missingPlayback
    }

    private var started: Double
    private var lastPacket: Double?
    private var lastSignal: Double?
    private var signalBegan: Double?
    private var signalSamples = 0
    private var recognized: Double?
    private var responseIDs: Set<String> = []
    private var pendingOutput: Double?
    private var lastText: Double?
    private var lastSound: Double?
    private var lastLevelUpdate = -Double.infinity
    public private(set) var level: Double = 0

    public init(at time: Double = 0) { started = time }

    /// True once per capture start. Playback cues never go through this path.
    @discardableResult
    public mutating func input(peak: Double, at now: Double) -> Bool {
        let first = lastPacket == nil
        lastPacket = now
        if now - lastLevelUpdate >= 0.065 {
            level = max(min(1, max(0, peak)), level * 0.48)
            lastLevelUpdate = now
        }
        // A single click, a local ready sound or echo from the far end should
        // not be diagnosed as speech. This is a hint, never a media gate.
        if peak >= 0.025, now - started > 0.25, now - (lastSound ?? -.infinity) > 0.5 {
            if let lastSignal, now - lastSignal > 1.2, signalSamples < 2 {
                signalBegan = nil
                signalSamples = 0
            }
            if signalBegan == nil { signalBegan = now }
            signalSamples = min(2, signalSamples + 1)
            lastSignal = now
        }
        return first
    }

    public mutating func heard(at now: Double) {
        recognized = now
        pendingOutput = nil
        clearSignal()
    }

    public mutating func beganResponse(_ id: String) {
        guard !id.isEmpty, responseIDs.count < 32 else { return }
        responseIDs.insert(id)
        clearSignal()
    }

    public mutating func endedResponse(_ id: String) { responseIDs.remove(id) }

    public mutating func replyText(at now: Double) {
        recognized = nil
        clearSignal()
        lastText = now
        if now - (lastSound ?? -.infinity) > 1, pendingOutput == nil { pendingOutput = now }
    }

    public mutating func replyAudio(at now: Double) {
        recognized = nil
        clearSignal()
        lastSound = now
        pendingOutput = nil
    }

    private mutating func clearSignal() {
        signalBegan = nil
        signalSamples = 0
    }

    public func inputGap(at now: Double) -> Double { now - (lastPacket ?? started) }

    public func phase(at now: Double) -> Phase {
        if inputGap(at: now) >= 4 { return .missingInput }
        guard lastPacket != nil else { return .startingMic }
        if let lastSound, now - lastSound < 0.6 { return .speaking }
        if let pendingOutput, now - pendingOutput >= 3 { return .missingPlayback }
        if !responseIDs.isEmpty { return .thinking }
        if let recognized { return now - recognized >= 8 ? .waiting : .heard }
        if let lastText, now - lastText < 1.5 { return .replying }
        if let signalBegan, signalSamples >= 2, now - signalBegan >= 5 { return .unrecognized }
        if lastSignal == nil && lastText == nil && lastSound == nil && now - started >= 7 { return .quietInput }
        return .listening
    }
}
