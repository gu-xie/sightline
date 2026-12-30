import XCTest
import SightlineCore
@testable import Sightline

@MainActor final class CheckupTests: XCTestCase {
    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate())
    }

    func testRehearsalDoesNotReachNetworkOrLedgerOrResumeCapture() async throws {
        var runtime = Runtime.demo()
        runtime.makeBridge = { XCTFail("Practice started WebRTC"); return SampleBridge() }
        runtime.readKey = { XCTFail("Practice read a provider key"); return "" }
        let app = Coordinator(runtime: runtime, ledger: try Ledger())
        let mic = try XCTUnwrap(runtime.microphone as? SampleMicrophone)
        let window = try XCTUnwrap(runtime.screen as? SampleWindow)
        app.beginChecks()
        let checks = try XCTUnwrap(app.checks)
        app.handle(.toggleLive)
        XCTAssertTrue(checks.gesture.contains("Control"))
        app.handle(.beginHold)
        app.handle(.endHold)
        app.toggleLive()
        app.toggleDictation()
        XCTAssertFalse(app.state.isBusy)
        XCTAssertFalse(mic.running)
        checks.testMic()
        try await wait { checks.level > 0 }
        XCTAssertTrue(mic.running)
        XCTAssertFalse(mic.voiceMode)
        XCTAssertEqual(mic.cuesPlayed, 0)
        checks.testMic(live: true)
        try await wait { checks.level > 0 }
        XCTAssertTrue(mic.voiceMode && checks.testingLive)
        XCTAssertEqual(mic.cuesPlayed, 1)
        let old = mic.onPCM
        checks.loadWindows()
        XCTAssertFalse(checks.testingLive)
        XCTAssertFalse(mic.running)
        old?(Data(repeating: 0x77, count: 4800))
        XCTAssertEqual(checks.level, 0)
        try await wait { !checks.windows.isEmpty }
        checks.preview(try XCTUnwrap(checks.windows.first))
        try await wait { checks.snapshot != nil }
        XCTAssertFalse(window.running)
        XCTAssertTrue(try app.ledger.usage().isEmpty)
        app.resetForSleep()
        XCTAssertNil(checks.snapshot)
        XCTAssertNil(app.checks)
        checks.testMic()
        XCTAssertFalse(mic.running)
        app.beginChecks()
        XCTAssertNil(app.checks)
    }

    func testLateWindowListAndStaleChecksNeverTakeOverAnActiveSession() async throws {
        let app = Coordinator(runtime: .demo(), ledger: try Ledger())
        defer { app.shutDown() }
        app.beginChecks()
        let checks = try XCTUnwrap(app.checks)
        checks.loadWindows()
        app.finishChecks()
        app.toggleLive()
        try await wait { app.micActive }
        checks.clear()
        checks.loadWindows()
        app.beginChecks()
        XCTAssertNil(app.checks)
        XCTAssertTrue(checks.windows.isEmpty)
        XCTAssertTrue(app.state.allowsLiveInput)
        XCTAssertTrue((app.runtime.microphone as? SampleMicrophone)?.running == true)
    }

    func testRejectsMalformedImageAndConvertsAlignedPlanes() async throws {
        XCTAssertNil(LocalChecks.image(Data(), width: 0, height: 0))
        XCTAssertNil(LocalChecks.image(Data(count: 400), width: .max, height: .max))
        XCTAssertNil(LocalChecks.image(Data(count: 8), width: 2, height: 2))
        let dimensions = (width: 642, height: 324)
        let nv12 = Data(repeating: 128, count: dimensions.width * dimensions.height * 3 / 2)
        let image = try XCTUnwrap(LocalChecks.image(nv12, width: dimensions.width, height: dimensions.height))
        XCTAssertEqual(image.size.width, CGFloat(dimensions.width))
        XCTAssertEqual(image.size.height, CGFloat(dimensions.height))
    }
}
