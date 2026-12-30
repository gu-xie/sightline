import Foundation
import SightlineCore

extension Coordinator {
    var liveRouter: RouterModel { meter?.record.router ?? preferences.router }

    func resetLiveInput() {
        liveSignal = LiveSignal(at: runtime.now())
        livePhase = .startingMic
        liveLevel = 0
    }

    func liveMilestone(_ label: String, _ icon: String) {
        guard liveMilestones.insert(label).inserted else { return }
        log(label, icon)
    }

    func noteLiveInput(_ pcm: Data) {
        let now = runtime.now()
        let first = liveSignal.input(peak: LocalChecks.peak(pcm), at: now)
        if first {
            liveMilestone("Microphone streaming", "mic")
            if readyCuePending {
                readyCuePending = false
                // Use the same playback graph as Live so echo cancellation has
                // a reference. Never enqueue the cue as microphone or reply data.
                runtime.microphone.play(Self.readyCue)
            }
        }
        refreshLiveSignal(at: now)
    }

    func refreshLiveSignal(at now: Double) {
        guard state.allowsLiveInput else { return }
        let phase = liveSignal.phase(at: now)
        if phase != livePhase {
            livePhase = phase
            if phase == .missingInput || phase == .unrecognized || phase == .missingPlayback || phase == .waiting {
                liveMilestone(liveTitle, "exclamationmark.triangle")
            }
        }
        let level = liveSignal.inputGap(at: now) >= 0.6 ? 0 : liveSignal.level
        if liveLevel != level { liveLevel = level }
    }

    var liveTitle: String {
        switch state.live {
        case .off: return "Ready"
        case .connecting: return "Connecting…"
        case .closing: return "Capture stopped"
        case .standby, .live: break
        }
        if state.dictation != .idle { return "Paused for dictation" }
        if state.muted { return "Mic muted" }
        if hub.proposal != nil { return "Review in Sightline" }
        switch livePhase {
        case .startingMic: return "Starting microphone…"
        case .listening: return state.live == .standby ? "Listening · Speak to wake" : "Listening"
        case .heard: return "Speech recognized"
        case .thinking: return "\(liveRouter.label) is working"
        case .replying: return "Reply received"
        case .speaking: return "Speaking"
        case .missingInput: return "No mic data"
        case .quietInput: return "Mic is quiet"
        case .unrecognized: return "No speech recognized"
        case .waiting: return "No reply yet"
        case .missingPlayback: return "Reply without audio"
        }
    }

    var liveHint: String {
        switch state.live {
        case .off: return ""
        case .connecting: return "Wait before speaking · Right ⌃ cancels"
        case .closing: return "Finalizing usage"
        case .standby, .live: break
        }
        if state.dictation != .idle { return "Live audio is paused" }
        if state.muted { return "Unmute to talk" }
        if hub.proposal != nil { return "A T3 request needs your approval" }
        switch livePhase {
        case .startingMic: return "Waiting for input from your Mac"
        case .missingInput: return "Check Sound → Input · Stopping soon"
        case .quietInput: return "Check Sound → Input if you’re speaking"
        case .unrecognized:
            return state.live == .standby ? "Try a longer phrase or disable standby" : "Check Sound → Input and try again"
        case .waiting: return "Live heard you · Still connected"
        case .missingPlayback: return "See the reply in Dashboard"
        case .heard: return "Waiting for a reply"
        case .thinking: return "Listening while you wait"
        case .replying, .speaking: return "You can interrupt at any time"
        case .listening:
            return state.live == .standby ? "Ask a question · Standby is billable" : "Ask a question or share a window"
        }
    }

    // A short, softly tapered 24 kHz mono cue. Generated locally once.
    static let readyCue: Data = {
        let samples = (0..<3_360).map { index -> Int16 in
            let t = Double(index) / 24_000
            let envelope = min(1, t * 125) * pow(1 - t / 0.14, 2)
            return Int16(5_500 * envelope * sin(2 * .pi * (720 + 720 * t) * t)).littleEndian
        }
        return samples.withUnsafeBytes { Data($0) }
    }()
}
