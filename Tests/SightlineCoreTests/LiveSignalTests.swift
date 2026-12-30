import XCTest
@testable import SightlineCore

final class LiveSignalTests: XCTestCase {
    func testSilenceIsDifferentFromMissingMicrophoneData() {
        var signal = LiveSignal()
        XCTAssertEqual(signal.phase(at: 0), .startingMic)
        XCTAssertEqual(signal.phase(at: 4.1), .missingInput)
        XCTAssertTrue(signal.input(peak: 0, at: 5))
        XCTAssertEqual(signal.phase(at: 5), .listening)
        XCTAssertFalse(signal.input(peak: 0, at: 7.2))
        XCTAssertEqual(signal.phase(at: 7.2), .quietInput)
        signal.input(peak: 0.2, at: 7.3)
        signal.input(peak: 0.3, at: 7.5)
        signal.input(peak: 0, at: 12.6)
        XCTAssertEqual(signal.phase(at: 12.6), .unrecognized)
        signal.heard(at: 13)
        XCTAssertEqual(signal.phase(at: 13), .heard)
        signal.input(peak: 0, at: 21)
        XCTAssertEqual(signal.phase(at: 21), .waiting)
        signal.replyText(at: 21.2)
        XCTAssertEqual(signal.phase(at: 21.2), .replying)
        signal.input(peak: 0, at: 24.3)
        XCTAssertEqual(signal.phase(at: 24.3), .missingPlayback)
        signal.replyAudio(at: 24.4)
        XCTAssertEqual(signal.phase(at: 24.4), .speaking)
        XCTAssertEqual(signal.phase(at: 25.5), .listening)
    }

    func testAcknowledgementDoesNotEndBackendWork() {
        var signal = LiveSignal()
        signal.input(peak: 0.3, at: 0.3)
        signal.heard(at: 0.5)
        signal.beganResponse("a")
        signal.beganResponse("a")
        signal.beganResponse("b")
        XCTAssertEqual(signal.phase(at: 0.6), .thinking)
        signal.replyAudio(at: 0.9)
        XCTAssertEqual(signal.phase(at: 1.0), .speaking)
        signal.endedResponse("b")
        XCTAssertEqual(signal.phase(at: 2), .thinking)
        signal.endedResponse("a")
        XCTAssertEqual(signal.phase(at: 2), .listening)
    }

    func testSeededAudioDropoutsAndLateProgress() {
        var seed: UInt64 = 0x1c9376f
        var signal = LiveSignal()
        var t = 0.0
        var packets = 0
        var last = 0.0
        for _ in 0..<10_000 {
            seed = 6364136223846793005 &* seed &+ 1
            t += Double(seed >> 60) / 10
            switch (seed >> 32) % 11 {
            case 0:
                signal = LiveSignal(at: t)
                packets = 0
                last = t
            case 1, 2, 3:
                let first = signal.input(peak: Double(seed & 255) / 100, at: t)
                XCTAssertEqual(first, packets == 0)
                packets += 1
                last = t
            case 4: signal.heard(at: t)
            case 5: signal.beganResponse("call")
            case 6: signal.endedResponse("call")
            case 7: signal.replyAudio(at: t)
            case 8: signal.replyText(at: t)
            default: break
            }
            XCTAssertTrue((0...1).contains(signal.level))
            XCTAssertEqual(signal.phase(at: t) == .missingInput, t - last >= 4)
            if packets == 0 && t - last < 4 { XCTAssertEqual(signal.phase(at: t), .startingMic) }
        }
    }

    func testLiveModelsAndStandbyOnTheWire() throws {
        let expected: [RouterModel: String] = [.astra: "gpt-6.3-astra", .astra62: "gpt-6.2-astra",
            .sol: "gpt-6.2-sol", .terra: "gpt-6.1-terra", .luna: "gpt-6-luna"]
        XCTAssertEqual(Set(RouterModel.allCases), Set(expected.keys))
        for (model, identifier) in expected {
            for timeout in [0, 30] {
                let request = LiveConfiguration(router: model, standby: timeout).request(offer: "offer")
                XCTAssertTrue(JSONSerialization.isValidJSONObject(request))
                let session = try XCTUnwrap(request["session"] as? JSONObject)
                XCTAssertEqual(session["model"] as? String, "gpt-live-1.2")
                XCTAssertEqual(session["store"] as? Bool, false)
                let policy = session["wake_policy"] as? JSONObject
                XCTAssertEqual(policy?["type"] as? String, timeout == 0 ? nil : "speech")
                XCTAssertEqual(policy?["vad_threshold"] as? Double, timeout == 0 ? nil : 0.35)
                XCTAssertEqual(session["idle_timeout_s"] as? Int, timeout == 0 ? nil : timeout)
                let delegation = try XCTUnwrap(session["delegation"] as? JSONObject)
                let config = try XCTUnwrap(delegation["responses"] as? JSONObject)
                XCTAssertEqual(config["model"] as? String, identifier)
                XCTAssertEqual((config["reasoning"] as? JSONObject)?["effort"] as? String, "low")
                XCTAssertNil(config["tool_choice"])
                XCTAssertNil(config["tools"])
                XCTAssertNil(config["parallel_tool_calls"])
                XCTAssertTrue((session["instructions"] as? String)?.contains(model.displayName) == true)
            }
        }
    }

    func testNewModelPricingAndStoredSelection() throws {
        let normal = TokenUsage(input: 1_000, cached: 100, write: 100, write12h: 200, output: 200)
        let long = TokenUsage(input: 300_000, cached: 100_000, write: 60_000, write12h: 40_000, output: 10_000)
        let db = try Ledger()
        XCTAssertEqual(RouterModel.terra.price(normal), 2_230)
        XCTAssertEqual(RouterModel.terra.price(long), 635_000)
        for model in [RouterModel.astra, .astra62] {
            XCTAssertEqual(model.price(normal), 17_840)
            XCTAssertEqual(model.price(long), 5_080_000)
            XCTAssertEqual(model.price(TokenUsage(input: 272_000)), 2_176_000)
            XCTAssertEqual(model.price(TokenUsage(input: 272_001)), 4_352_016)
            var meter = LiveMeter(router: model, at: 0, standby: true)
            for _ in 0..<2 {
                meter.response(id: "response", usage: ["input_tokens": 1_000, "output_tokens": 200])
            }
            XCTAssertEqual(meter.record.backend, 16_000)
            try db.save(meter.record)
        }
        XCTAssertEqual(Set(try db.usage().map(\.router)), [.astra, .astra62])
    }
}
