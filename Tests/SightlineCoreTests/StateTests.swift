import XCTest
@testable import SightlineCore

final class StateTests: XCTestCase {
    func testBareKeysAndChords() {
        var g = GestureMachine()
        for key in [GestureMachine.Key.command, .control] {
            XCTAssertNil(g.feed(.down(key), at: 1))
            XCTAssertNil(g.feed(.chord, at: 1.1))
            XCTAssertNil(g.feed(.up(key), at: 1.2))
            XCTAssertNil(g.feed(.down(key), at: 2))
            XCTAssertEqual(g.feed(.up(key), at: 2.2), key == .command ? .toggleDictation : .toggleLive)
        }
        XCTAssertNil(g.feed(.down(.command), at: 4))
        XCTAssertEqual(g.feed(.tick, at: 4.35), .beginHold)
        XCTAssertEqual(g.feed(.tick, at: 4.40), nil)
        XCTAssertEqual(g.feed(.chord, at: 5), .abandonHold)
        XCTAssertNil(g.feed(.up(.command), at: 6))
        XCTAssertNil(g.feed(.down(.control), at: 7))
        XCTAssertNil(g.feed(.up(.control), at: 7.41))
    }

    func testEarlyHoldTickAndWatchdog() {
        var gesture = GestureMachine()
        XCTAssertNil(gesture.feed(.down(.command), at: 1))
        XCTAssertNil(gesture.feed(.tick, at: 1.299))
        XCTAssertEqual(gesture.timeUntilHold(at: 1.299) ?? -1, 0.001, accuracy: 0.0001)
        XCTAssertEqual(gesture.feed(.tick, at: 1.301), .beginHold)
        XCTAssertNil(gesture.timeUntilHold(at: 1.301))
        XCTAssertEqual(gesture.feed(.tick, at: 301.1), .abandonHold)
        XCTAssertNil(gesture.feed(.up(.command), at: 301.2))
        XCTAssertNil(gesture.feed(.down(.command), at: 302))
        XCTAssertEqual(gesture.feed(.up(.command), at: 302.302), .toggleDictation)
    }

    func testPrivacyInvariantsUnderFaults() {
        for seed in 1...2000 {
            var random = UInt64(seed)
            var state = SessionState()
            for step in 0..<180 {
                random = random &* 6364136223846793005 &+ 1442695040888963407
                let old = state
                let stale = (random >> 55) % 3 == 0
                let live = stale ? state.liveEpoch &- 1 : state.liveEpoch
                let dict = stale ? state.dictationEpoch &- 1 : state.dictationEpoch
                let screen = stale ? state.screenEpoch &- 1 : state.screenEpoch
                switch (random >> 32) % 14 {
                case 0: state.startLive()
                case 1: state.connected(live, standby: true)
                case 2: state.setStandby(false, epoch: live)
                case 3: state.beginShare()
                case 4: state.screenReady(screen)
                case 5: state.toggleMute()
                case 6: state.pauseVideo()
                case 7: state.startDictation()
                case 8: state.transcribe(dict)
                case 9: state.clearDictation(dict)
                case 10: state.stopLive()
                case 11: state.closed(live)
                case 12: state.setStandby(true, epoch: live)
                default: state.connected(live, standby: false)
                }
                let failed = (!state.live.connected && (state.sharing || state.screenStarting || state.allowsLiveInput || state.allowsPlayback))
                    || (state.dictation != .idle && (state.sharing || state.allowsLiveInput || state.allowsPlayback || state.allowsTools))
                    || (state.muted && (state.allowsLiveInput || state.allowsTools))
                    || (old.live == .closing && state.live.connected)
                    || (old.live == .off && state.live.connected)
                if failed { return XCTFail("seed \(seed), step \(step): \(old) -> \(state)") }
            }
        }
    }
}
