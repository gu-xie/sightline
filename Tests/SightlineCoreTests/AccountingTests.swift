import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SightlineCore

final class AccountingTests: XCTestCase {
    override func tearDown() {
        AccountingStub.reset()
        super.tearDown()
    }

    func testLiveCorrectionChangesOnlyOneRejectedParameter() async throws {
        let api = stubbedAPI()
        for parameter in ["session.wake_policy.vad_threshold", "session.delegation.acknowledgement_delay_ms",
                          "session.delegation.responses.reasoning.effort"] {
            var offers = [JSONObject]()
            var clientIDs = Set<String>()
            AccountingStub.respond { request in
                if let id = request.value(forHTTPHeaderField: "X-Client-Request-Id"), UUID(uuidString: id) != nil {
                    clientIDs.insert(id)
                }
                guard let offer = try? JSONSerialization.jsonObject(with: request.bodyData) as? JSONObject
                else { return (500, "{}") }
                offers.append(offer)
                if offers.count == 1 {
                    return (400, #"{"error":{"code":"unsupported_parameter","param":"\#(parameter)"}}"#)
                }
                return (201, #"{"transport":{"sdp":"answer"}}"#)
            }
            let answer = try await api.connect(offer: "offer", configuration: .init(router: .sol, tools: VoiceTool.allCases), key: "fixture")
            XCTAssertEqual(answer, "answer")
            XCTAssertEqual(offers.count, 2)
            XCTAssertEqual(clientIDs.count, 2)
            var expected = try XCTUnwrap(offers.first)
            var session = try XCTUnwrap(expected["session"] as? JSONObject)
            if parameter.hasSuffix("vad_threshold") {
                session["wake_policy"] = ["type": "speech"]
            } else {
                var delegation = try XCTUnwrap(session["delegation"] as? JSONObject)
                if parameter.hasSuffix("effort") {
                    var responses = try XCTUnwrap(delegation["responses"] as? JSONObject)
                    responses.removeValue(forKey: "reasoning")
                    delegation["responses"] = responses
                } else {
                    delegation.removeValue(forKey: "acknowledgement_delay_ms")
                }
                session["delegation"] = delegation
            }
            expected["session"] = session
            let actual = try XCTUnwrap(offers.last)
            XCTAssertEqual(try JSONSerialization.data(withJSONObject: actual, options: .sortedKeys),
                           try JSONSerialization.data(withJSONObject: expected, options: .sortedKeys))
        }
    }

    func testAmbiguousOrSensitiveRejectionsNeverTriggerLiveRetries() async throws {
        let api = stubbedAPI()
        let cases: [(Int, String)] = [
            (400, "not JSON"),
            (400, #"{"error":{"type":"invalid_request_error","message":"private-words"}}"#),
            (400, #"{"error":{"code":"unsupported_parameter","param":"session.store"}}"#),
            (400, #"{"error":{"code":"unsupported_parameter","param":"session.delegation.responses.service_tier"}}"#),
            (400, #"{"error":{"code":"unsupported_parameter","param":"session.delegation.responses.model"}}"#),
            (400, #"{"error":{"code":"unsupported_parameter","param":"session.delegation.responses.tools"}}"#),
            (400, #"{"error":{"code":"unsupported_parameter","param":"session.delegation.responses.parallel_tool_calls"}}"#),
            (400, #"{"error":{"code":"unknown_parameter","param":"session.wake_policy.vad_threshold"}}"#),
            (400, #"{"error":{"code":"content_policy_violation","param":"session.delegation.acknowledgement_delay_ms"}}"#),
            (422, #"{"error":{"code":"unknown_parameter","param":"session.delegation.acknowledgement_delay_ms"}}"#),
            (500, #"{"error":{"code":"unknown_parameter","param":"session.delegation.acknowledgement_delay_ms"}}"#)
        ]
        for (status, body) in cases {
            var calls = 0
            AccountingStub.respond { _ in calls += 1; return (status, body) }
            do {
                _ = try await api.connect(offer: "private-sdp", configuration: .init(router: .sol, standby: 0), key: "fixture")
                XCTFail("Expected rejection")
            } catch let error as ServiceError {
                XCTAssertEqual(error.explicitlyRejected, status == 400 || status == 422)
                XCTAssertFalse(error.localizedDescription.contains("private-"))
            }
            XCTAssertEqual(calls, 1)
        }
    }

    func testSecondRejectionStopsAndDictationIsNeverResent() async throws {
        let api = stubbedAPI()
        var requests = 0
        AccountingStub.respond { _ in
            requests += 1
            return (400, #"{"error":{"code":"unknown_parameter","param":"session.delegation.acknowledgement_delay_ms","message":"private words"}}"#)
        }
        do {
            _ = try await api.connect(offer: "offer", configuration: .init(router: .sol), key: "fixture")
            XCTFail("Expected a rejection after one correction")
        } catch ServiceError.invalidRequest(let problem) {
            XCTAssertTrue(problem.title.contains("GPT-6.2 Sol"))
            XCTAssertFalse(problem.details.contains("private words"))
        }
        XCTAssertEqual(requests, 2)
        do {
            _ = try await api.transcribe(pcm: Data(count: 4800), vocabulary: "private words", key: "fixture")
            XCTFail("Expected a transcription rejection")
        } catch ServiceError.invalidRequest(let problem) {
            XCTAssertTrue(problem.title.contains("Dictation"))
            XCTAssertFalse(problem.details.contains("private words"))
            XCTAssertNil(problem.correction)
        }
        XCTAssertEqual(requests, 3)
    }

    func testRejectionDetailsUseOnlyKnownFieldsAndValidRequestIdentifiers() {
        let requestID = "req_" + String(repeating: "abcd", count: 8)
        func parse(_ json: String, id: String? = nil, correct: Bool = true) -> OpenAIRejection {
            .init(operation: .live(.sol), status: 400, payload: Data(json.utf8),
                  requestID: id, clientID: UUID(), mayCorrect: correct)
        }
        let rejected = parse(#"{"error":{"code":"invalid_function_parameters","param":"tools[3].parameters","message":"private-message"}}"#, id: requestID)
        XCTAssertTrue(rejected.rejectedTools)
        XCTAssertTrue(rejected.details.contains(requestID))
        XCTAssertTrue(rejected.details.contains("session.delegation.responses.tools"))
        let secret = parse(#"{"error":{"param":"session.model.private-field","code":"private-key","message":"private-text"}}"#, id: "req_private")
        XCTAssertNil(secret.parameter)
        XCTAssertNil(secret.code)
        XCTAssertNil(secret.requestID)
        let known = #"{"error":{"code":"unknown_parameter","message":"Unknown parameter: 'session.wake_policy.vad_threshold'. private-message"}}"#
        XCTAssertEqual(parse(known).correction, .wake)
        XCTAssertNil(parse(known, correct: false).correction)
        for item in [rejected, secret, parse(known), parse(String(repeating: "private-", count: 8193))] {
            XCTAssertFalse((item.details + item.title + item.guidance + String(describing: item)).contains("private"))
        }
    }

    func testTranscribeWithUsageValidatesDurationField() async throws {
        let pcm = Data(repeating: 2, count: Wave.bytesPerSecond)
        let api = stubbedAPI()

        AccountingStub.respond { _ in
            (200, #"{"text":"  hello world  ","languages":[{"code":"en"},{"code":"fr"}],"usage":{"type":"duration","seconds":12.5}}"#)
        }
        let valid = try await api.transcribeWithUsage(pcm: pcm, vocabulary: "OpenAI", key: "fixture")
        XCTAssertEqual(valid.text, "hello world")
        XCTAssertEqual(valid.billedSeconds, 12.5)

        let invalidPayloads = [
            #"{"text":"token billed","languages":[{"code":"en"}],"usage":{"type":"tokens","input_tokens":14,"output_tokens":45,"total_tokens":59}}"#,
            #"{"text":"missing usage","languages":[]}"#,
            #"{"text":"zero duration","usage":{"type":"duration","seconds":0}}"#,
            #"{"text":"negative duration","usage":{"type":"duration","seconds":-3}}"#,
            #"{"text":"huge duration","usage":{"type":"duration","seconds":999999}}"#,
            #"{"text":"bool duration","usage":{"type":"duration","seconds":true}}"#,
            #"{"text":"string duration","usage":{"type":"duration","seconds":"5"}}"#
        ]
        for payload in invalidPayloads {
            AccountingStub.respond { _ in (200, payload) }
            let result = try await api.transcribeWithUsage(pcm: pcm, vocabulary: "", key: "fixture")
            XCTAssertFalse(result.text.isEmpty)
            XCTAssertNil(result.billedSeconds, "Expected nil billedSeconds for payload: \(payload)")
        }

        AccountingStub.respond { _ in
            (200, #"{"text":"   ","languages":[],"usage":{"type":"duration","seconds":2}}"#)
        }
        do {
            _ = try await api.transcribeWithUsage(pcm: pcm, vocabulary: "", key: "fixture")
            XCTFail("Expected noSpeech")
        } catch {
            XCTAssertEqual(error as? ServiceError, .noSpeech)
        }
    }

    func testKeywordsFiltersUnicodeNewlinesAndNUL() {
        let input = [
            "SwiftUI",
            "Bad\u{000B}VT",
            "Bad\u{000C}FF",
            "Bad\u{0085}NEL",
            "Bad\u{2028}LS",
            "Bad\u{2029}PS",
            "Bad\0NUL",
            "\0LeadingNUL",
            "TrailingNUL\0",
            "Angle<Tag>",
            "Valid-Term_2"
        ].joined(separator: ", ")
        XCTAssertEqual(OpenAIClient.keywords(input), ["SwiftUI", "Valid-Term_2"])
        XCTAssertEqual(OpenAIClient.keywords("Alpha\nBeta\r\nGamma,Alpha"), ["Alpha", "Beta", "Gamma"])
    }

    func testCleanupReserveConservativeBoundAndCap() {
        let tiny = OpenAIClient.cleanupReserve("ship it")
        let medium = OpenAIClient.cleanupReserve(String(repeating: "a", count: 1_000))
        let maxAllowed = OpenAIClient.cleanupReserve(String(repeating: "a", count: OpenAIClient.maxCleanupInputBytes))

        XCTAssertGreaterThan(tiny, 0)
        XCTAssertGreaterThan(medium, tiny)
        XCTAssertGreaterThan(maxAllowed, medium)

        // Verify reserve >= worst-case actual Luna cost (30m cache write + full capped output).
        for sample in ["ship it", String(repeating: "x", count: 500), String(repeating: "字", count: 4_000)] {
            let maxOut = OpenAIClient.cleanupMaxOutputTokens(for: sample)
            XCTAssertTrue((16...4_096).contains(maxOut))
            let promptUpper = Int64(OpenAIClient.cleanupInstructions.utf8.count)
                + Int64(sample.utf8.count)
                + OpenAIClient.cleanupPromptOverheadTokens
            let worstCase = RouterModel.luna.price(
                TokenUsage(input: promptUpper, write: promptUpper, output: Int64(maxOut))
            )
            XCTAssertGreaterThanOrEqual(OpenAIClient.cleanupReserve(sample), worstCase)
        }

        // Max output tokens stays capped even for large text.
        XCTAssertEqual(OpenAIClient.cleanupMaxOutputTokens(for: String(repeating: "a", count: 24_000)), 4_096)
    }

    func testCleanWithUsageSendsBoundedParamsAndRejectsOversizedWithoutNetwork() async throws {
        let api = stubbedAPI()
        var requestCount = 0
        AccountingStub.respond { request in
            requestCount += 1
            let body = try? JSONSerialization.jsonObject(with: request.bodyData) as? JSONObject
            XCTAssertEqual(body?["model"] as? String, "gpt-6-luna")
            XCTAssertEqual(body?["store"] as? Bool, false)
            XCTAssertEqual(body?["service_tier"] as? String, "default")
            let maxOut = body?["max_output_tokens"] as? Int ?? 0
            XCTAssertEqual(maxOut, OpenAIClient.cleanupMaxOutputTokens(for: "hello there"))
            return (200, #"{"id":"resp_ok","status":"completed","output":[{"id":"msg_1","type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Hello there."}]}],"usage":{"input_tokens":120,"input_tokens_details":{"cached_tokens":20,"cache_write_tokens":40,"ttl_12h_tokens":10},"output_tokens":12,"output_tokens_details":{"reasoning_tokens":0},"total_tokens":132}}"#)
        }

        let oversized = String(repeating: "a", count: OpenAIClient.maxCleanupInputBytes + 1)
        do {
            _ = try await api.cleanWithUsage(oversized, key: "fixture")
            XCTFail("Expected oversized input rejection")
        } catch let error as ServiceError {
            XCTAssertEqual(error, .rejected(413))
            XCTAssertTrue(error.explicitlyRejected)
        }
        XCTAssertEqual(requestCount, 0)

        let blank = try await api.cleanWithUsage("   \n ", key: "fixture")
        XCTAssertNil(blank.text)
        XCTAssertEqual(blank.cost, 0)
        XCTAssertEqual(requestCount, 0)

        let cleaned = try await api.cleanWithUsage("hello there", key: "fixture")
        XCTAssertEqual(cleaned.text, "Hello there.")
        // fresh=60*100 + cached=20*10 + write30m=30*125 + write12h=10*250 + output=12*500
        // = 6_000 + 200 + 3_750 + 2_500 + 6_000 = 18_450 -> (18_450 + 500)/1_000 = 18
        XCTAssertEqual(cleaned.cost, 18)
        XCTAssertEqual(requestCount, 1)
    }

    func testCleanWithUsageOutputFilteringAndIncompleteUsagePreservation() async throws {
        let api = stubbedAPI()

        // 1. Incomplete response: nil text, usage preserved.
        AccountingStub.respond { _ in
            (200, #"{"id":"resp_inc","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"id":"msg_1","type":"message","role":"assistant","status":"incomplete","content":[{"type":"output_text","text":"Partial"}]}],"usage":{"input_tokens":100,"output_tokens":50,"total_tokens":150}}"#)
        }
        let incomplete = try await api.cleanWithUsage("some dictation", key: "fixture")
        XCTAssertNil(incomplete.text)
        XCTAssertEqual(incomplete.cost, 35)
        do {
            _ = try await api.polish("some dictation", key: "fixture")
            XCTFail("Expected polish wrapper to throw invalidResponse on incomplete output")
        } catch {
            XCTAssertEqual(error as? ServiceError, .invalidResponse)
        }

        // 2. Completed response with refusal / empty output: nil text, usage preserved.
        AccountingStub.respond { _ in
            (200, #"{"id":"resp_ref","status":"completed","output":[{"id":"msg_1","type":"message","role":"assistant","status":"completed","content":[{"type":"refusal","refusal":"Cannot comply"}]}],"usage":{"input_tokens":100,"output_tokens":10,"total_tokens":110}}"#)
        }
        let refusal = try await api.cleanWithUsage("some dictation", key: "fixture")
        XCTAssertNil(refusal.text)
        XCTAssertEqual(refusal.cost, 15)

        // 3. Only completed assistant message items' output_text are accepted; reasoning/incomplete ignored.
        AccountingStub.respond { _ in
            (200, #"{"id":"resp_mix","status":"completed","output":[{"id":"rs_1","type":"reasoning","status":"completed","content":[{"type":"output_text","text":"INTERNAL"}]},{"id":"msg_inc","type":"message","role":"assistant","status":"incomplete","content":[{"type":"output_text","text":"HALF"}]},{"id":"msg_ok","type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Clean output."}]}],"usage":{"input_tokens":100,"output_tokens":10,"total_tokens":110}}"#)
        }
        let mixed = try await api.cleanWithUsage("some dictation", key: "fixture")
        XCTAssertEqual(mixed.text, "Clean output.")
        XCTAssertEqual(mixed.cost, 15)

        // 4. Only non-message / incomplete message items: nil text, usage preserved.
        AccountingStub.respond { _ in
            (200, #"{"id":"resp_only_rs","status":"completed","output":[{"id":"rs_1","type":"reasoning","status":"completed","content":[{"type":"output_text","text":"INTERNAL"}]},{"id":"msg_inc","type":"message","role":"assistant","status":"incomplete","content":[{"type":"output_text","text":"HALF"}]}],"usage":{"input_tokens":200,"output_tokens":20,"total_tokens":220}}"#)
        }
        let noCompletedMessage = try await api.cleanWithUsage("some dictation", key: "fixture")
        XCTAssertNil(noCompletedMessage.text)
        XCTAssertEqual(noCompletedMessage.cost, 30)

        // 5. Completed message without usage reports nil cost (not 0).
        AccountingStub.respond { _ in
            (200, #"{"id":"resp_no_usage","status":"completed","output":[{"id":"msg_1","type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Clean."}]}]}"#)
        }
        let noUsage = try await api.cleanWithUsage("some dictation", key: "fixture")
        XCTAssertEqual(noUsage.text, "Clean.")
        XCTAssertNil(noUsage.cost)
    }

    func testPricingRatesAndContextBoundariesMatchDocs() {
        // Exact 272_000 short vs 272_001 long boundary (pricing.md).
        XCTAssertEqual(RouterModel.luna.price(TokenUsage(["input_tokens": 272_000])), 27_200)
        XCTAssertEqual(RouterModel.luna.price(TokenUsage(["input_tokens": 272_001])), 54_400)
        XCTAssertEqual(RouterModel.sol.price(TokenUsage(["input_tokens": 272_000])), 544_000)
        XCTAssertEqual(RouterModel.sol.price(TokenUsage(["input_tokens": 272_001])), 1_088_004)

        // Verify 1M-token rates for Luna and Sol (short & long) including 12h writes.
        // Luna short: fresh $0.10, cached $0.01, 30m $0.125, 12h $0.25, output $0.50
        XCTAssertEqual(RouterModel.luna.price(TokenUsage(input: 100_000, cached: 10_000, write: 20_000, write12h: 30_000, output: 10_000)),
                       4_000 + 100 + 2_500 + 7_500 + 5_000)
        // Luna long: fresh $0.20, cached $0.02, 30m $0.25, 12h $0.50, output $0.75
        XCTAssertEqual(RouterModel.luna.price(TokenUsage(input: 300_000, cached: 50_000, write: 50_000, write12h: 100_000, output: 20_000)),
                       20_000 + 1_000 + 12_500 + 50_000 + 15_000)
        // Sol short: fresh $2.00, cached $0.10, 30m $2.50, 12h $5.00, output $10.00
        XCTAssertEqual(RouterModel.sol.price(TokenUsage(input: 100_000, cached: 10_000, write: 20_000, write12h: 30_000, output: 10_000)),
                       80_000 + 1_000 + 50_000 + 150_000 + 100_000)
        // Sol long: fresh $4.00, cached $0.20, 30m $5.00, 12h $10.00, output $15.00
        XCTAssertEqual(RouterModel.sol.price(TokenUsage(input: 300_000, cached: 100_000, write: 60_000, write12h: 40_000, output: 10_000)),
                       400_000 + 20_000 + 300_000 + 400_000 + 150_000)

        // Nested cache_write_tokens_details and direct ttl_12h_tokens without cache_write_tokens.
        let nested = TokenUsage([
            "input_tokens": 1_000,
            "output_tokens": 0,
            "input_tokens_details": [
                "cached_tokens": 100,
                "cache_write_tokens": 300,
                "cache_write_tokens_details": ["ttl_30m_tokens": 100, "ttl_12h_tokens": 200]
            ]
        ])
        XCTAssertEqual(nested, TokenUsage(input: 1_000, cached: 100, write: 100, write12h: 200, output: 0))

        let only12h = TokenUsage([
            "input_tokens": 1_000,
            "input_tokens_details": ["cached_tokens": 100, "ttl_12h_tokens": 200]
        ])
        XCTAssertEqual(only12h, TokenUsage(input: 1_000, cached: 100, write: 0, write12h: 200, output: 0))

        // Clamping when ttl_12h_tokens exceeds remaining input, plus Bool/negative rejection.
        let clamped = TokenUsage([
            "input_tokens": 500,
            "input_tokens_details": ["cached_tokens": 400, "ttl_12h_tokens": 300],
            "output_tokens": true
        ])
        XCTAssertEqual(clamped, TokenUsage(input: 500, cached: 400, write: 0, write12h: 100, output: 0))
    }

    func testLiveMeterTimingFinalizationAndResponseUsageGuards() throws {
        var meter = LiveMeter(router: .luna, at: 10, standby: false)
        meter.tick(at: 70, active: true, sharing: true)
        meter.tick(at: 100, active: true, sharing: false)
        meter.reconcile(["seconds": 90, "video_seconds": 30], final: true)
        XCTAssertEqual(meter.record.service, 85_000)
        XCTAssertEqual(meter.record.seconds, 90)
        XCTAssertFalse(meter.record.estimated)

        // Post-finalization tick (e.g. applyGates during stopLive) must not alter confirmed totals.
        meter.tick(at: 115, active: false, sharing: false)
        XCTAssertEqual(meter.record.service, 85_000)
        XCTAssertEqual(meter.record.seconds, 90)
        XCTAssertFalse(meter.record.estimated)

        // Late non-final update must not un-finalize estimated state.
        meter.reconcile(["seconds": 90, "video_seconds": 30], final: false)
        XCTAssertFalse(meter.record.estimated)

        // Late missing expected response usage still marks estimated = true.
        meter.response(id: "late-missing", usage: nil, expectsUsage: true)
        XCTAssertTrue(meter.record.estimated)

        // Replay of already-accounted response without usage must not mark estimated.
        var clean = LiveMeter(router: .luna, at: 0, standby: false)
        let tokens: JSONObject = ["input_tokens": 1_000, "output_tokens": 100]
        clean.response(id: "r1", usage: tokens, expectsUsage: true)
        clean.response(id: "r1", usage: nil, expectsUsage: true)
        clean.response(id: "r2", usage: nil, expectsUsage: false)
        clean.response(id: "", usage: nil, expectsUsage: false)
        clean.reconcile(["seconds": 20], final: true)
        XCTAssertEqual(clean.record.backend, 150)
        XCTAssertFalse(clean.record.estimated)

        // Empty usage dict on expected response marks estimated.
        var emptyUsage = LiveMeter(router: .luna, at: 0, standby: false)
        emptyUsage.response(id: "r1", usage: [:], expectsUsage: true)
        emptyUsage.reconcile(["seconds": 20], final: true)
        XCTAssertTrue(emptyUsage.record.estimated)

        // Non-finite timestamps and JSON Bool seconds are ignored safely.
        var guarded = LiveMeter(router: .luna, at: .nan, standby: false)
        guarded.tick(at: .infinity, active: true, sharing: false)
        guarded.tick(at: 30, active: true, sharing: false)
        XCTAssertEqual(guarded.record.seconds, 30)
        let boolJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(#"{"seconds":true}"#.utf8)) as? JSONObject
        )
        guarded.reconcile(boolJSON, final: true)
        XCTAssertTrue(guarded.record.estimated)
        XCTAssertEqual(guarded.record.service, 25_000)

        // Dictation non-finite / negative durations clamp safely without trapping.
        XCTAssertEqual(UsageRecord.dictation(seconds: .nan).service, 0)
        XCTAssertEqual(UsageRecord.dictation(seconds: -10).service, 0)
        XCTAssertEqual(UsageRecord.dictation(seconds: .infinity).service, 0)

        // Existing UsageRecord JSON decodes without schema migration.
        let id = UUID()
        let legacyJSON = """
        {"id":"\(id.uuidString)","date":0,"kind":"dictation","seconds":60,"service":4500,"backend":15,"estimated":false,"router":"gpt-6-luna","pricing":"2026-12-29"}
        """
        let decoded = try JSONDecoder().decode(UsageRecord.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.service, 4_500)
        XCTAssertEqual(decoded.backend, 15)
        XCTAssertFalse(decoded.estimated)
    }

    private func stubbedAPI() -> OpenAIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AccountingStub.self]
        return OpenAIClient(configuration: config)
    }
}

private extension URLRequest {
    var bodyData: Data {
        if let body = httpBody { return body }
        guard let stream = httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}

#if canImport(Darwin)
extension AccountingStub: @unchecked Sendable {}
#endif
private final class AccountingStub: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> (Int, String))?

    static func respond(_ block: @escaping (URLRequest) -> (Int, String)) {
        lock.lock()
        handler = block
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let block = Self.handler
        Self.lock.unlock()
        let (code, body) = block?(request) ?? (500, #"{"error":{"message":"unconfigured"}}"#)
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
