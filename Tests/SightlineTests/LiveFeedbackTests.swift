import XCTest
import SightlineCore
@testable import Sightline

extension AppTests {
    func testReadySoundPlaysOnlyOncePerSessionAndNeverCountsAsAReply() async throws {
        for enabled in [true, false] {
            let (app, bridge) = try await ready()
            let mic = try XCTUnwrap(app.runtime.microphone as? SampleMicrophone)
            defer { app.shutDown() }
            app.preferences.readySound = enabled
            bridge.autoWake = false
            app.handle(.toggleLive)
            XCTAssertEqual(app.liveTitle, "Connecting…")
            XCTAssertEqual(mic.cuesPlayed, 0)
            try await eventually { app.liveLevel > 0 }
            XCTAssertEqual(app.livePhase, .listening)
            XCTAssertTrue(app.liveTitle.contains("Speak to wake"))
            XCTAssertEqual(mic.cuesPlayed, enabled ? 1 : 0)
            XCTAssertTrue(app.captions.isEmpty)
            XCTAssertTrue(bridge.events.isEmpty)
            app.toggleMute()
            XCTAssertEqual(app.liveLevel, 0)
            XCTAssertEqual(app.liveTitle, "Mic muted")
            app.toggleMute()
            try await eventually { app.liveLevel > 0 }
            XCTAssertEqual(mic.cuesPlayed, enabled ? 1 : 0)
            XCTAssertTrue(app.activity.allSatisfy { !$0.text.contains("Reply audio") })
            let stale = mic.onPCM
            app.handle(.toggleLive)
            stale?(Data(repeating: 12, count: 960))
            XCTAssertEqual(app.liveLevel, 0)
            XCTAssertFalse(app.micActive)
        }
    }

    func testLostMicStopsButMuteAndDictationDoNotTriggerWatchdog() async throws {
        var clock = 0.0
        var runtime = Runtime.demo()
        runtime.now = { clock }
        let mic = try XCTUnwrap(runtime.microphone as? SampleMicrophone)
        let app = Coordinator(runtime: runtime, ledger: try Ledger())
        defer { app.shutDown() }
        app.toggleLive()
        try await eventually { app.liveLevel > 0 }
        app.toggleMute()
        clock += 30
        app.tick()
        XCTAssertTrue(app.state.live.connected)
        app.toggleMute()
        app.toggleDictation()
        clock += 30
        app.tick()
        XCTAssertTrue(app.state.live.connected)
        app.cancelDictation()
        try await eventually { app.liveLevel > 0 }
        mic.stop()
        clock += 4
        app.tick()
        XCTAssertEqual(app.livePhase, .missingInput)
        XCTAssertEqual(app.liveLevel, 0)
        clock += 6
        app.tick()
        XCTAssertFalse(app.micActive || app.state.allowsPlayback || app.state.allowsVideo)
        try await eventually { app.state.live == .off }
        XCTAssertTrue(app.issue?.contains("No microphone data") == true)
    }

    func testBackendRejectionNamesSelectedModelAndSurvivesLateClosure() async throws {
        let (app, bridge) = try await ready()
        defer { app.shutDown() }
        var toasts = [String]()
        app.toast = { text, _ in toasts.append(text) }
        app.preferences.router = .astra
        app.toggleLive()
        try await eventually { app.micActive }
        app.preferences.router = .luna
        XCTAssertEqual(app.liveRouter, .astra)
        bridge.emit(["type": "error", "error": [
            "code": "responses_validation_failed", "message": "secret provider detail"
        ]])
        try await eventually { app.state.live == .off }
        XCTAssertEqual(toasts.last, app.issue)
        XCTAssertTrue(app.issue?.contains("GPT-6.3 Astra") == true)
        XCTAssertFalse(toasts.contains { $0.contains("secret") })
        XCTAssertTrue(app.hasKey)
        XCTAssertFalse(app.micActive)
        XCTAssertEqual(app.records.first?.router, .astra)
    }

    func testRecognizedSpeechAndPendingBackendCannotSurviveStop() async throws {
        let (app, bridge) = try await ready()
        defer { app.shutDown() }
        bridge.autoWake = false
        app.preferences.router = .astra
        app.toggleLive()
        try await eventually { app.livePhase == .listening }
        let late = bridge.onEvent
        bridge.emit(["type": "session.input_transcript.delta", "delta": "private first words"])
        XCTAssertEqual(app.livePhase, .heard)
        XCTAssertEqual(app.captions, "")
        bridge.emit(["type": "session.delegation.created",
                     "delegation": ["id": "d", "target": "responses", "response_id": "r"]])
        XCTAssertEqual(app.livePhase, .thinking)
        XCTAssertTrue(app.liveTitle.contains("Astra"))
        XCTAssertTrue(app.activity.allSatisfy { !$0.text.contains("private") })
        app.toggleLive()
        try await eventually { app.state.live == .off }
        late?(Data(#"{"type":"session.output_transcript.delta","delta":"old"}"#.utf8))
        XCTAssertEqual(app.liveTitle, "Ready")
        XCTAssertEqual(app.liveLevel, 0)
        XCTAssertEqual(app.captions, "")
    }

    func testModelAndCuePreferenceRoundTrip() throws {
        for model in RouterModel.allCases {
            var options = Preferences()
            options.router = model
            options.readySound = false
            options.dailyLimit = 0.35
            let recovered = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(options))
            XCTAssertEqual(recovered.router, model)
            XCTAssertFalse(recovered.readySound)
            XCTAssertEqual(recovered.dailyLimit, 0.35)
        }
        let original = Data(#"{"router":"gpt-6.2-sol","standby":0,"sessionLimit":0.05}"#.utf8)
        let loaded = try JSONDecoder().decode(Preferences.self, from: original)
        XCTAssertEqual(loaded.router, .sol)
        XCTAssertTrue(loaded.readySound)
        XCTAssertEqual(loaded.standby, 0)
        XCTAssertEqual(loaded.sessionLimit, 0.05)
    }
}
