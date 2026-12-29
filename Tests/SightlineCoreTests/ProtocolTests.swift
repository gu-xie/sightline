import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SightlineCore

final class ProtocolTests: XCTestCase {
    func testToolsRequireAnExactSchema() {
        XCTAssertEqual(VoiceTool.list.parse("{}"), [:])
        XCTAssertNil(VoiceTool.send.parse(#"{"thread":"A","message":"do it","auto":true}"#))
        XCTAssertNil(VoiceTool.interrupt.parse(#"{"thread":""}"#))
        XCTAssertNil(VoiceTool.launch.parse(#"{"title":"x","message":"y","runtimeMode":"full-access"}"#))
        XCTAssertNil(VoiceTool(rawValue: "run_command"))
        for tool in VoiceTool.allCases {
            XCTAssertTrue(JSONSerialization.isValidJSONObject(tool.spec))
            XCTAssertEqual(tool.spec["strict"] as? Bool, true)
        }
    }

    func testReplayedAndFailedDelegations() throws {
        var machine = Delegations()
        let created: JSONObject = ["type": "response.created", "response": ["id": "one"]]
        let item: JSONObject = ["type": "response.output_item.done", "item":
            ["type":"function_call", "call_id":"tool1","name":"list_threads","arguments":"{}"]]
        let done: JSONObject = ["type":"response.completed","response":["id":"one"]]
        for event in [created, item, created, item] { XCTAssertNil(machine.receive(delegation: "a", event: event)) }
        XCTAssertNil(machine.receive(delegation: "b", event: created))
        XCTAssertNil(machine.receive(delegation: "b", event: ["type":"response.failed"]))
        let batch = try XCTUnwrap(machine.receive(delegation: "a", event: done))
        XCTAssertEqual(batch.calls.count, 1)
        XCTAssertEqual(batch.calls.first?.id, "tool1")
        for event in [done, created, item, done] { XCTAssertNil(machine.receive(delegation: "a", event: event)) }
        let output = batch.calls[0].output(["result":true])
        XCTAssertEqual((output["item"] as? JSONObject)?["call_id"] as? String, "tool1")
    }

    func testLiveNegotiation() async throws {
        let api = fakeAPI()
        let answer = try await api.connect(offer: "offer", configuration: .init(tools: [.list, .launch]), key: "fixture")
        XCTAssertEqual(answer, "local-answer")
        XCTAssertEqual(LiveConfiguration(standby: 0).request(offer: "s")["session"].flatMap { $0 as? JSONObject }?["store"] as? Bool, false)
    }

    func testDictationRequestsAndCleanup() async throws {
        let api = fakeAPI()
        let bytes = Data(repeating: 4, count: Wave.bytesPerSecond)
        let vocab = "T3,T3,Invalid<term>, Bad\u{2028}Line, Bad\u{2029}Para, Bad\u{0085}Nel, Bad\u{000B}VT, Bad\u{000C}FF, Bad\0Null, SwiftUI"
        let transcribed = try await api.transcribeWithUsage(pcm: bytes, vocabulary: vocab, key: "fixture")
        XCTAssertEqual(transcribed.text, "ship it")
        XCTAssertEqual(transcribed.billedSeconds, 2)
        let words = try await api.transcribe(pcm: bytes, vocabulary: vocab, key: "fixture")
        XCTAssertEqual(words, "ship it")
        let cleanedWithUsage = try await api.cleanWithUsage(words, key: "fixture")
        XCTAssertEqual(cleanedWithUsage.text, "Ship it.")
        XCTAssertEqual(cleanedWithUsage.cost, 15)
        let cleaned = try await api.polish(words, key: "fixture")
        XCTAssertEqual(cleaned.text, "Ship it.")
        XCTAssertEqual(cleaned.cost, 15)
        let wave = try Wave.encode(bytes)
        XCTAssertEqual(wave.count, bytes.count + 44)
        XCTAssertEqual(String(decoding: wave.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(wave.suffix(bytes.count), bytes)
        XCTAssertThrowsError(try Wave.encode(Data(count: 4_801)))
        XCTAssertThrowsError(try Wave.encode(Data(count: Wave.limit + 2)))
    }

    func testErrorRedaction() async {
        do {
            _ = try await fakeAPI().connect(offer: "s", configuration: .init(), key: "bad")
            XCTFail("Expected a rejection")
        } catch {
            XCTAssertEqual(error as? ServiceError, .unauthorized)
            XCTAssertFalse(error.localizedDescription.contains("server-private"))
        }
    }

    private func fakeAPI() -> OpenAIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OpenAIStub.self]
        return OpenAIClient(configuration: config)
    }
}

#if canImport(Darwin)
extension OpenAIStub: @unchecked Sendable {}
#endif
private final class OpenAIStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(url.host, "api.openai.com")
        XCTAssertEqual(request.httpMethod, "POST")
        var data = request.httpBody ?? Data()
        if let input = request.httpBodyStream {
            input.open()
            defer { input.close() }
            var chunk = [UInt8](repeating: 0, count: 8192)
            while input.hasBytesAvailable {
                let n = input.read(&chunk, maxLength: chunk.count)
                if n <= 0 { break }
                data.append(contentsOf: chunk.prefix(n))
            }
        }
        let result: String
        let auth = request.value(forHTTPHeaderField: "Authorization")
        var code = 200
        if auth != "Bearer fixture" {
            code = 401
            result = #"{"error":{"message":"server-private"}}"#
        } else if url.path == "/v1/audio/transcriptions" {
            let raw = String(decoding: data, as: UTF8.self)
            XCTAssertTrue(raw.contains("gpt-transcribe"))
            XCTAssertTrue(raw.contains("RIFF"))
            XCTAssertFalse(raw.contains("Invalid"))
            XCTAssertFalse(raw.contains("Bad"))
            XCTAssertEqual(raw.components(separatedBy: "keywords[]").count, 3)
            result = #"{"text":" ship it ","languages":[{"code":"en"}],"usage":{"type":"duration","seconds":2}}"#
        } else if url.path == "/v1/live/sessions" {
            code = 201
            let body = try? JSONSerialization.jsonObject(with: data) as? JSONObject
            let session = body?["session"] as? JSONObject
            XCTAssertEqual(session?["model"] as? String, "gpt-live-1.2")
            XCTAssertEqual(session?["store"] as? Bool, false)
            XCTAssertEqual(session?["idle_timeout_s"] as? Int, 30)
            XCTAssertEqual((body?["transport"] as? JSONObject)?["sdp"] as? String, "offer")
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture"))
            result = #"{"session":{"id":"live_123"},"transport":{"type":"webrtc","sdp":"local-answer"}}"#
        } else {
            XCTAssertEqual(url.path, "/v1/responses")
            let request = try? JSONSerialization.jsonObject(with: data) as? JSONObject
            XCTAssertEqual(request?["store"] as? Bool, false)
            XCTAssertEqual(request?["service_tier"] as? String, "default")
            let maxOutput = request?["max_output_tokens"] as? Int
            XCTAssertNotNil(maxOutput)
            XCTAssertTrue((16...4_096).contains(maxOutput ?? 0))
            XCTAssertEqual(request?["input"] as? String, "ship it")
            result = #"{"id":"resp_123","status":"completed","output":[{"id":"msg_123","type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Ship it."}]}],"usage":{"input_tokens":100,"input_tokens_details":{"cached_tokens":0,"cache_write_tokens":0},"output_tokens":10,"output_tokens_details":{"reasoning_tokens":0},"total_tokens":110}}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(result.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
