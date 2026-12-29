import XCTest
import AppKit
import SightlineCore
@testable import Sightline

@MainActor final class AppTests: XCTestCase {
    func ready() async throws -> (Coordinator, SampleBridge) {
        let bridge = SampleBridge()
        var runtime = Runtime.demo()
        runtime.makeBridge = { bridge }
        let coordinator = Coordinator(runtime: runtime, ledger: try Ledger())
        await coordinator.prepare()
        return (coordinator, bridge)
    }

    func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(4))
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testRightSideFlagsAndMixedModifierGuard() async {
        var machine = GestureMachine()
        let ctrl = CGEventFlags(rawValue: 0x2000).union(.maskControl)
        let cmd = CGEventFlags(rawValue: 0x10).union(.maskCommand)
        func feed(_ key: UInt16, _ flags: CGEventFlags, _ at: Double) -> GestureMachine.Action? {
            machine.feed(GestureMachine.modifier(code: key, flags: flags), at: at)
        }
        XCTAssertNil(feed(62, ctrl, 1))
        XCTAssertEqual(feed(62, [], 1.1), .toggleLive)
        XCTAssertNil(feed(54, cmd, 2))
        XCTAssertEqual(feed(54, [], 2.1), .toggleDictation)
        XCTAssertNil(feed(62, ctrl, 3))
        XCTAssertNil(feed(54, cmd.union(ctrl), 3.1))
        XCTAssertNil(feed(62, cmd, 3.2))
        XCTAssertNil(feed(54, [], 3.3))
        XCTAssertNil(feed(59, .maskControl, 4))
        XCTAssertNil(feed(59, [], 4.1))
        XCTAssertNil(feed(62, ctrl.union(.maskShift), 5))
        XCTAssertNil(feed(62, [], 5.1))
    }

    func testDualTriggersDictationIsolationAndStop() async throws {
        let (app, bridge) = try await ready()
        defer { app.shutDown() }
        app.handle(.toggleLive)
        try await eventually { app.state.live == .live && bridge.audioBytes > 0 }
        XCTAssertTrue(bridge.gates.mic)
        XCTAssertFalse(bridge.gates.video)
        app.chooseWindow()
        try await eventually { !app.windowChoices.isEmpty }
        app.selectWindow(try XCTUnwrap(app.windowChoices.first))
        try await eventually { bridge.frames == 1 }
        XCTAssertTrue(bridge.gates.video)
        let count = bridge.audioBytes
        app.handle(.beginHold)
        XCTAssertFalse(bridge.gates.playback || bridge.gates.mic || bridge.gates.video)
        try await eventually { app.recordingSeconds > 0.15 }
        XCTAssertEqual(bridge.audioBytes, count)
        app.handle(.endHold)
        XCTAssertEqual(app.state.dictation, .transcribing)
        try await eventually { app.state.dictation == .idle }
        XCTAssertEqual(app.transcript, "Take the creek trail before the afternoon rain.")
        XCTAssertFalse(bridge.gates.video)
        XCTAssertTrue(bridge.gates.mic && bridge.gates.playback)
        XCTAssertEqual(app.records.count, 1)
        app.handle(.toggleLive)
        XCTAssertFalse(bridge.gates.mic || bridge.gates.video || bridge.gates.playback)
        XCTAssertFalse(app.micActive)
        try await eventually { app.state.live == .off }
        XCTAssertFalse(bridge.open)
        XCTAssertEqual(app.records.count, 2)
        XCTAssertEqual(try app.ledger.usage().count, 2)
    }

    func testTapStartThenSlowPressStopsAndInterruptedShortcutCancels() async throws {
        let (app, _) = try await ready()
        defer { app.shutDown() }
        app.handle(.toggleDictation)
        app.appendPCM(Data(count: 19_200))
        app.handle(.beginHold)
        app.handle(.endHold)
        XCTAssertFalse(app.micActive)
        XCTAssertEqual(app.state.dictation, .transcribing)
        app.hotkeys.onEscape()
        XCTAssertEqual(app.state.dictation, .transcribing)
        try await eventually { app.showResult }
        app.handle(.beginHold)
        XCTAssertTrue(app.micActive)
        app.hotkeys.onDisabled()
        XCTAssertFalse(app.micActive)
        XCTAssertTrue(app.recording.isEmpty)
        XCTAssertNil(app.heldEpoch)
        XCTAssertNil(app.recordingTimer)
        XCTAssertEqual(app.state.dictation, .idle)
        XCTAssertTrue(Hotkeys.bareEscape(code: 53, flags: []))
        XCTAssertFalse(Hotkeys.bareEscape(code: 53, flags: [.maskCommand, .maskAlternate]))
        XCTAssertFalse(Hotkeys.bareEscape(code: 53, flags: .maskControl))
    }

    func testSpeechWithoutFirstResumeAndExplicitStandby() async throws {
        let (app, bridge) = try await ready()
        defer { app.shutDown() }
        bridge.autoWake = false
        app.toggleLive()
        app.preferences.standby = 0
        try await eventually { app.micActive }
        XCTAssertEqual(app.state.live, .standby)
        app.chooseWindow()
        try await eventually { !app.windowChoices.isEmpty }
        app.selectWindow(try XCTUnwrap(app.windowChoices.first))
        try await eventually { app.state.sharing }
        XCTAssertTrue(bridge.events.isEmpty)
        bridge.emit(["type":"session.input_transcript.delta","delta":"Hello"])
        XCTAssertTrue(app.state.allowsTools)
        XCTAssertEqual(bridge.events.first?["type"] as? String, "session.thinking.append")
        bridge.emit(["type":"session.paused"])
        app.pauseScreen()
        bridge.emit(["type":"session.output_transcript.delta","delta":"Delayed"])
        XCTAssertFalse(app.state.allowsTools)
        bridge.emit(["type":"session.resumed"])
        XCTAssertEqual(bridge.events.count, 2)
        XCTAssertTrue((bridge.events.last?["content"] as? String)?.contains("paused") == true)
        bridge.shouldClose = false
        app.resetForSleep()
        XCTAssertEqual(app.state.live, .off)
        XCTAssertFalse(app.micActive || bridge.open)
    }

    func testStartAndShareBindsWindowToThatStartOnly() async throws {
        let (app, bridge) = try await ready()
        defer { app.shutDown() }
        app.chooseWindow()
        try await eventually { !app.windowChoices.isEmpty }
        let selected = try XCTUnwrap(app.windowChoices.first)
        app.selectWindow(selected)
        XCTAssertEqual(app.state.live, .connecting)
        app.toggleLive()
        XCTAssertNil(app.window)
        app.selectWindow(selected)
        XCTAssertEqual(app.state.live, .off)
        app.toggleLive()
        try await eventually { app.micActive }
        XCTAssertFalse(app.state.sharing || bridge.gates.video)
    }

    func testPreferencesPreserveLimitsAcrossFormatChanges() throws {
        let data = Data(#"{"dailyLimit":0.08,"sessionLimit":-1,"gesture":"hold","router":"retired","fps":999,"standby":99}"#.utf8)
        let stored = try JSONDecoder().decode(Preferences.self, from: data)
        XCTAssertEqual(stored.dailyLimit, 0.08)
        XCTAssertEqual(stored.sessionLimit, 0.01)
        XCTAssertEqual(stored.gesture, .hold)
        XCTAssertEqual(stored.fps, 1)
        XCTAssertEqual(stored.standby, 30)
        XCTAssertFalse(stored.polish)
        let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(stored))
        XCTAssertEqual(restored.dailyLimit, stored.dailyLimit)
    }

    func testQueuedTailAtReleaseAndMuteSurvivesDictation() async throws {
        let (app, bridge) = try await ready()
        let mic = try XCTUnwrap(app.runtime.microphone as? SampleMicrophone)
        defer { app.shutDown() }
        app.toggleLive()
        try await eventually { app.state.live.connected }
        app.toggleMute()
        XCTAssertTrue(mic.inputMuted)
        XCTAssertFalse(bridge.gates.mic)
        app.toggleDictation()
        XCTAssertFalse(mic.inputMuted)
        mic.tail = Data(repeating: 2, count: 9_600)
        app.toggleDictation()
        try await eventually { app.showResult }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(app.records.first).seconds, 0.2)
        XCTAssertTrue(mic.inputMuted)
        XCTAssertFalse(bridge.gates.mic)
        app.toggleMute()
        XCTAssertTrue(bridge.gates.mic)
        XCTAssertFalse(mic.inputMuted)
    }

    func testCancelledLaunchAndLateEvents() async throws {
        let (app, bridge) = try await ready()
        app.toggleLive()
        let old = bridge.onEvent
        app.toggleLive()
        XCTAssertEqual(app.state.live, .off)
        old?(Data(#"{"type":"session.started"}"#.utf8))
        XCTAssertFalse(app.micActive)
        XCTAssertFalse(bridge.open)
        XCTAssertEqual(app.state.live, .off)
        XCTAssertEqual(app.currentCost, 0)
        app.shutDown()
    }

    func testLocalStopBeforeDelayedFinalUsage() async throws {
        let (app, bridge) = try await ready()
        bridge.shouldClose = false
        app.toggleLive()
        try await eventually { app.micActive }
        let start = ContinuousClock.now
        app.stopLive()
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(100))
        XCTAssertFalse(app.micActive || bridge.gates.mic || bridge.gates.video)
        XCTAssertTrue(bridge.open)
        XCTAssertEqual(app.state.live, .closing)
        app.toggleLive()
        XCTAssertEqual(app.state.live, .closing)
        bridge.emit(["type":"session.closed", "usage":["seconds":60,"video_seconds":0]])
        XCTAssertEqual(app.state.live, .off)
        XCTAssertFalse(bridge.open)
        XCTAssertEqual(app.records.first?.service, 50_000)
        XCTAssertEqual(app.records.first?.estimated, false)
    }

    func testFatalTransportFailureSkipsGraceAndClosesAllGates() async throws {
        let (app, bridge) = try await ready()
        bridge.shouldClose = false
        app.toggleLive()
        try await eventually { app.micActive }
        let lateFailure = bridge.onFailure
        lateFailure?("private failure details")
        XCTAssertEqual(app.state.live, .off)
        XCTAssertFalse(app.micActive || bridge.open || bridge.gates.mic || bridge.gates.video || bridge.gates.playback)
        XCTAssertEqual(app.records.first?.estimated, true)
        XCTAssertFalse(app.issue?.contains("private failure") == true)
        lateFailure?("duplicate")
        XCTAssertEqual(app.records.count, 1)
    }

    func testLostRemoteClose() async throws {
        let (app, bridge) = try await ready()
        bridge.shouldClose = false
        app.toggleLive()
        try await eventually { app.micActive }
        app.stopLive()
        try await eventually { app.state.live == .off }
        XCTAssertFalse(bridge.open)
        XCTAssertEqual(app.records.first?.estimated, true)
    }

    func testDisplayWakeAndFastUserSwitchCannotBypassScreenLock() async throws {
        let (app, bridge) = try await ready()
        app.toggleLive()
        try await eventually { app.micActive }
        for reason in [Coordinator.PrivacyBlock.lock, .session, .display, .sleep] { app.resetForSleep(reason) }
        XCTAssertFalse(bridge.open || app.micActive)
        for reason in [Coordinator.PrivacyBlock.sleep, .session, .display, .display] {
            app.wake(reason)
            app.toggleLive()
            app.toggleDictation()
            app.beginChecks()
            XCTAssertTrue(app.shouldStopForPrivacy)
            XCTAssertNil(app.checks)
            XCTAssertFalse(app.state.isBusy || app.micActive)
        }
        app.wake(.lock)
        XCTAssertFalse(app.shouldStopForPrivacy || app.state.isBusy)
        app.beginChecks()
        XCTAssertNotNil(app.checks)
        app.shutDown()
    }

    func testLockDuringDictationCancelsUploadAndClearsText() async throws {
        let (app, _) = try await ready()
        app.toggleDictation()
        app.appendPCM(Data(count: Wave.bytesPerSecond))
        app.toggleDictation()
        try await eventually { app.dictationCharge != nil }
        app.resetForSleep()
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertFalse(app.showResult || app.state.isBusy || app.micActive)
        XCTAssertEqual(app.transcript, "")
        app.toggleLive()
        XCTAssertEqual(app.state.live, .off)
    }

    func testToolApprovalThenStandbyGroupsUpdates() async throws {
        let (app, bridge) = try await ready()
        defer { app.shutDown() }
        app.toggleLive()
        try await eventually { app.micActive }
        bridge.exampleTool()
        try await eventually { app.hub.proposal != nil }
        let client = try XCTUnwrap(app.runtime.threads as? SampleThreads)
        XCTAssertFalse(client.calls.contains { $0.0 == "t3_thread_launch" })
        app.hub.resolve(true)
        try await eventually { app.hub.operations.count == 1 }
        let launch = try XCTUnwrap(client.calls.first { $0.0 == "t3_thread_launch" }?.1)
        XCTAssertEqual(launch["runtimeMode"] as? String, "approval-required")
        XCTAssertEqual(launch["projectId"] as? String, "p")
        XCTAssertEqual((launch["workspaceStrategy"] as? JSONObject)?["type"] as? String, "worktree")
        XCTAssertEqual(launch["clientRequestId"] as? String, app.hub.operations.first?.id.uuidString)
        XCTAssertEqual(bridge.events.compactMap { $0["type"] as? String }, ["response.item.create","response.create"])
        bridge.emit(["type":"session.paused"])
        try await eventually { app.hub.unread.count == 1 }
        XCTAssertEqual(bridge.events.count, 2)
        bridge.emit(["type":"session.resumed"])
        app.quietUntil = 0
        app.deliverUpdates()
        app.deliverUpdates()
        XCTAssertEqual(bridge.events.count, 3)
        XCTAssertEqual(bridge.events.last?["type"] as? String, "session.commentary.append")
        XCTAssertEqual(try app.ledger.operations().first?.stage, .completed)
    }

    func testQueuedBatchesContinueOnceAndBudgetStopsImmediately() async throws {
        let (app, bridge) = try await ready()
        defer { app.shutDown() }
        app.toggleLive()
        try await eventually { app.state.allowsTools }
        bridge.emit(["type":"error","error":["code":"immutable_field_update"]])
        XCTAssertEqual(app.state.live, .live)
        bridge.exampleTool()
        try await eventually { app.hub.proposal != nil }
        let first = app.hub.proposal?.id
        bridge.exampleTool()
        app.hub.resolve(false)
        try await eventually { app.hub.proposal != nil && app.hub.proposal?.id != first }
        app.hub.resolve(false)
        try await eventually { bridge.events.count == 3 }
        XCTAssertEqual(bridge.events.map { $0["type"] as? String },
                       ["response.item.create", "response.item.create", "response.create"])
        app.preferences.sessionLimit = 0.02
        bridge.emit(["type":"response.event", "delegation_id":NSNull(), "event":[
            "type":"response.completed", "response_id":"costly",
            "response":["usage":["input_tokens":100_000,"output_tokens":120]]
        ] as JSONObject])
        XCTAssertFalse(app.micActive)
        XCTAssertFalse(app.state.live.connected)
        XCTAssertTrue(app.issue?.contains("Budget") == true)
    }

    func testStopCancelsPendingReviewAndBarsReplays() async throws {
        let (app, bridge) = try await ready()
        app.toggleLive()
        try await eventually { app.state.live == .live }
        bridge.exampleTool()
        try await eventually { app.hub.proposal != nil }
        let id = app.hub.proposal?.id
        app.stopLive()
        app.hub.resolve(true, id: id)
        try await eventually { app.state.live == .off }
        XCTAssertNil(app.hub.proposal)
        XCTAssertTrue(try app.ledger.operations().isEmpty)
        XCTAssertEqual(bridge.events.compactMap { $0["type"] as? String }, ["session.close"])
    }

    func testBudgetStopIdleAndActive() async throws {
        let (app, bridge) = try await ready()
        app.preferences.sessionLimit = 0.01
        app.toggleLive()
        XCTAssertEqual(app.state.live, .off)
        app.preferences.sessionLimit = 0.05
        app.toggleLive()
        try await eventually { app.micActive }
        bridge.emit(["type":"session.usage.updated", "usage":["seconds":61]])
        app.tick()
        XCTAssertFalse(bridge.gates.mic)
        try await eventually { !bridge.open }
        XCTAssertTrue(app.issue?.contains("Budget") == true)
    }

    func testUnknownResultIsJournaledWithoutRetry() async throws {
        let (app, bridge) = try await ready()
        defer { app.shutDown() }
        let client = try XCTUnwrap(app.runtime.threads as? SampleThreads)
        client.hook = { name, _ in
            if name == "t3_thread_launch" { throw ServiceError.network }
            return nil
        }
        app.toggleLive()
        try await eventually { app.micActive }
        bridge.exampleTool()
        try await eventually { app.hub.proposal != nil }
        app.hub.resolve(true)
        try await eventually { app.hub.operations.first?.stage == .unknown }
        XCTAssertEqual(try app.ledger.operations().first?.stage, .unknown)
        XCTAssertEqual(client.calls.filter { $0.0 == "t3_thread_launch" }.count, 1)
    }
}
