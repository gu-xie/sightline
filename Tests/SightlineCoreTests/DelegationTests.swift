import XCTest
@testable import SightlineCore

final class DelegationTests: XCTestCase {
    func testNullableDelegationsUseResponseIDsAndRejectAmbiguity() throws {
        var queue = Delegations()
        for id in ["a", "b"] {
            _ = queue.receive(delegation: "", event: ["type": "response.created", "response": ["id": id]])
        }
        func item(_ id: String) -> JSONObject {
            ["type": "response.output_item.done", "item": ["type": "function_call", "call_id": id,
                "name": "list_threads", "arguments": "{}"]]
        }
        XCTAssertNil(queue.receive(delegation: "", event: item("ambiguous")))
        for id in ["a", "b"] {
            var exact = item("call-" + id)
            exact["response_id"] = id
            _ = queue.receive(delegation: "", event: exact)
        }
        for id in ["b", "a"] {
            let terminal: JSONObject = ["type": "response.completed", "response": ["id": id]]
            let batch = try XCTUnwrap(queue.receive(delegation: "", event: terminal))
            XCTAssertEqual(batch.calls.map(\.id), ["call-" + id])
            XCTAssertNil(queue.receive(delegation: "", event: terminal))
        }
    }

    func testDisconnectedViewerHasNoThreadTools() throws {
        let session = try XCTUnwrap(LiveConfiguration().request(offer: "sdp")["session"] as? JSONObject)
        let delegation = try XCTUnwrap(session["delegation"] as? JSONObject)
        let backend = try XCTUnwrap(delegation["responses"] as? JSONObject)
        XCTAssertNil(backend["tool_choice"])
        XCTAssertNil(backend["parallel_tool_calls"])
        XCTAssertEqual(backend["service_tier"] as? String, "default")
        XCTAssertNil(backend["tools"])
        XCTAssertTrue((session["instructions"] as? String)?.contains("unavailable") == true)
    }
}
