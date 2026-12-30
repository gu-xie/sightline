import XCTest
import SightlineCore
@testable import Sightline

extension AppTests {
    func testManualUpdateDefersDuringLiveDictationAndUnsavedResult() async throws {
        let (app, _) = try await ready()
        defer { app.shutDown() }
        let updates = app.updates
        updates.preview(.ready("2.0")) { [weak app] in app?.canRestartForUpdate == true }
        XCTAssertTrue(updates.permitsRelaunch)
        app.toggleLive()
        XCTAssertFalse(updates.permitsRelaunch)
        try await eventually { app.state.live == .live }
        app.toggleMute()
        updates.check()
        XCTAssertEqual(updates.phase, .ready("2.0"))
        XCTAssertFalse(updates.permitsRelaunch)
        app.toggleLive()
        try await eventually { app.state.live == .off }
        app.toggleDictation()
        XCTAssertFalse(updates.permitsRelaunch)
        try await eventually { app.recordingSeconds > 0.12 }
        app.finishDictation()
        XCTAssertFalse(updates.permitsRelaunch)
        try await eventually { app.showResult }
        XCTAssertFalse(updates.permitsRelaunch)
        updates.check()
        XCTAssertTrue(updates.hasUpdate)
        app.dismissResult()
        XCTAssertTrue(updates.permitsRelaunch)
        updates.check()
        XCTAssertEqual(updates.phase, .current)
    }

    func testManualChecksRemainAvailableWithBackgroundChecksOff() async throws {
        let (app, _) = try await ready()
        defer { app.shutDown() }
        let updates = app.updates
        updates.preview(.available("2.0")) { [weak app] in app?.canRestartForUpdate == true }
        updates.setDownloads(false)
        updates.setChecks(false)
        updates.setDownloads(true)
        XCTAssertFalse(updates.checks || updates.downloads)
        app.beginChecks()
        updates.check()
        XCTAssertTrue(updates.hasUpdate)
        app.finishChecks()
        app.isSavingKey = true
        updates.check()
        XCTAssertTrue(updates.hasUpdate)
        app.isSavingKey = false
        updates.check()
        XCTAssertEqual(updates.phase, .current)
        XCTAssertFalse(updates.checks)
        XCTAssertTrue(app.records.isEmpty)
        XCTAssertFalse(app.micActive)
    }

    func testSeededRestartDecisionsWhileSessionsChange() throws {
        let app = Coordinator(runtime: .demo(), ledger: try Ledger())
        let updates = app.updates
        var seed: UInt64 = 0xA91F_35AB
        var allowed = 0
        var blocked = 0
        for _ in 0..<10_000 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let epoch = app.state.liveEpoch
            let dictation = app.state.dictationEpoch
            switch (seed >> 32) % 15 {
            case 0: app.state.startLive()
            case 1: app.state.connected(epoch, standby: seed.isMultiple(of: 2))
            case 2: app.state.setStandby(seed.isMultiple(of: 2), epoch: epoch)
            case 3: app.state.toggleMute()
            case 4: app.state.startDictation()
            case 5: app.state.transcribe(dictation)
            case 6: app.state.clearDictation(dictation)
            case 7: app.state.stopLive()
            case 8: app.state.closed(epoch)
            case 9: app.state.closed(epoch &- 1)
            case 10: app.isSavingKey.toggle()
            case 11: app.showResult.toggle()
            case 12: app.resetForSleep(.lock)
            case 13: app.wake(.lock)
            default: app.state.clearDictation(dictation &- 1)
            }
            let safe = app.state.live == .off && app.state.dictation == .idle &&
                !app.isSavingKey && !app.showResult && !app.shouldStopForPrivacy
            XCTAssertEqual(updates.permitsRelaunch, safe)
            if safe { allowed += 1 } else { blocked += 1 }
        }
        XCTAssertGreaterThan(allowed, 0)
        XCTAssertGreaterThan(blocked, 0)
    }

    func testNonReleaseDoesNotStartAnUpdater() {
        let updates = SoftwareUpdates()
        updates.start(bundle: Bundle(for: Self.self), canRestart: { true })
        updates.check()
        XCTAssertEqual(updates.phase, .inactive)
        XCTAssertNil(updates.lastCheck)
        XCTAssertFalse(updates.canCheck || updates.checks || updates.downloads)
    }
}
