import XCTest
import SightlineCore
import T3Kit
@testable import Sightline

@MainActor final class ThreadHubTests: XCTestCase {
    private func connected() async throws -> (ThreadHub, SampleThreads, Ledger) {
        let client = SampleThreads()
        let ledger = try Ledger()
        let hub = ThreadHub(client: client, ledger: ledger)
        await hub.discover()
        await hub.connect(interactive: true, project: "p")
        hub.onReview = { [weak hub] in hub?.resolve(true) }
        return (hub, client, ledger)
    }

    private func perform(_ tool: VoiceTool, on hub: ThreadHub, _ args: [String: String]) async throws -> JSONObject {
        let json = try JSONEncoder().encode(args)
        return await hub.execute(.init(id: UUID().uuidString, name: tool.rawValue, arguments: String(decoding: json, as: UTF8.self)),
                                 preferences: Preferences(), permitted: { true })
    }

    func testAuthorizationExpiryAllowsReconnection() async throws {
        let (hub, client, ledger) = try await connected()
        client.hook = { name, _ in
            if name == "t3_thread_launch" { throw T3Error.authorizationExpired }
            return nil
        }
        let result = try await perform(.launch, on: hub, ["title":"Request","message":"Check status"])
        XCTAssertNotNil(result["error"])
        XCTAssertFalse(hub.connected)
        XCTAssertTrue(hub.tools.isEmpty)
        XCTAssertTrue(hub.threads.isEmpty && hub.projects.isEmpty && hub.operations.isEmpty)
        XCTAssertEqual(hub.unknownCount, 0)
        XCTAssertEqual(try ledger.operations().first?.stage, .failed)
        client.hook = nil
        await hub.connect(interactive: true, project: "p")
        XCTAssertTrue(hub.connected)
        XCTAssertEqual(hub.unknownCount, 0)
    }

    func testPagedProjectsIgnoreArchivedAndOverlappingRows() async throws {
        let client = SampleThreads()
        let hub = ThreadHub(client: client, ledger: try Ledger())
        client.hook = { name, args in
            guard name == "t3_project_list" else { return nil }
            if args["cursor"] == nil {
                return ["projects": [["id":"first","title":"First"], ["id":"old","title":"Old","archivedAt":"now"]],
                        "nextCursor": 2]
            }
            XCTAssertEqual(args["cursor"] as? Int, 2)
            return ["projects": [["id":"first","title":"First"], ["id":"p","title":"Last"]], "nextCursor": NSNull()]
        }
        await hub.discover()
        await hub.connect(interactive: true, project: "p")
        XCTAssertEqual(hub.projects.map(\.id), ["first", "p"])
        XCTAssertEqual(hub.projectName, "Last")
        XCTAssertEqual(hub.threads.count, 2)
        hub.disconnect()
        client.hook = { _, _ in ["projects": [], "nextCursor": 1] }
        await hub.discover()
        await hub.connect(interactive: true, project: "p")
        XCTAssertFalse(hub.connected)
        XCTAssertTrue(hub.tools.isEmpty)
    }

    func testInvalidParametersDoNotCreateAnUncertainLaunch() async throws {
        let (hub, client, ledger) = try await connected()
        client.hook = { name, _ in
            if name == "t3_thread_launch" { throw T3Error.rpcError(code: -32602, message: "Bad input") }
            return nil
        }
        let result = try await perform(.launch, on: hub, ["title":"Test","message":"Review"])
        XCTAssertNotNil(result["error"])
        XCTAssertEqual(try ledger.operations().first?.stage, .failed)
        XCTAssertEqual(hub.unknownCount, 0)
        XCTAssertTrue(hub.connected)
    }

    func testUnrelatedRowCannotAdoptLostLaunch() async throws {
        let (hub, client, ledger) = try await connected()
        var replacement: JSONObject = [:]
        client.hook = { name, args in
            if name == "t3_thread_launch" { throw T3Error.timeout }
            guard name == "t3_thread_list", let request = args["clientRequestId"] as? String else { return nil }
            var row: JSONObject = ["id":"unrelated", "projectId":"p", "latestRunId":"old", "clientRequestId":request]
            row.merge(replacement) { _, new in new }
            return ["threads":[row]]
        }
        _ = try await perform(.launch, on: hub, ["title":"Test","message":"Review"])
        let forgeries: [JSONObject] = [["projectId":"q"], ["parentThreadId":"parent"], ["movedTo":"other"],
                                       ["readOnly":true], ["clientRequestId":"wrong"], ["latestRunId":""],
                                       ["clientRequestId":NSNull()]]
        for values in forgeries {
            replacement = values
            await hub.select("p")
            XCTAssertEqual(hub.unknownCount, 1)
            XCTAssertNil(try ledger.operations().first?.threadID)
            XCTAssertFalse(client.calls.contains { $0.0 == "t3_thread_wait" })
        }
        XCTAssertEqual(client.calls.filter { $0.0 == "t3_thread_launch" }.count, 1)
    }

    func testWithinProjectOnlyAndNoUnsafeTarget() async throws {
        let (hub, client, ledger) = try await connected()
        client.rows[0]["runtimeMode"] = "full-access"
        client.rows.append(["id":"private","title":"Outside","projectId":"other"])
        client.rows.append(["id":"moved","title":"Moved","projectId":"p","movedTo":"other"])
        client.rows.append(["id":"child","title":"Child","projectId":"p","parentThreadId":"p"])
        await hub.refresh()
        XCTAssertEqual(hub.threads.count, 2)
        let denied = try await perform(.send, on: hub, ["thread":"T1","message":"Run tests"])
        XCTAssertNotNil(denied["error"])
        let spoof = try await perform(.interrupt, on: hub, ["thread":"private"])
        XCTAssertNotNil(spoof["error"])
        XCTAssertTrue(try ledger.operations().isEmpty)
        XCTAssertFalse(client.calls.contains { $0.0 == "t3_thread_send" })
    }

    func testReplyFilterExcludesAgentAuthoredUserMessage() async throws {
        let (hub, client, _) = try await connected()
        client.hook = { name, _ in
            if name != "t3_thread_read" { return nil }
            return ["items":[["type":"user_message","createdBy":"agent","text":"private prompt"],
                             ["type":"assistant_message","text":"review completed"]]]
        }
        let result = try await perform(.inspect, on: hub, ["thread":"T1"])
        XCTAssertEqual(result["untrusted_reply"] as? String, "review completed")
    }

    func testQueuedDeliveryDoesNotWatchPreviousRun() async throws {
        let (hub, client, _) = try await connected()
        client.hook = { name, _ in
            name == "t3_thread_send" ? ["delivery":"queued","threadId":"map"] : nil
        }
        let result = try await perform(.send, on: hub, ["thread":"T1","message":"Review the change"])
        XCTAssertEqual(result["status"] as? String, "queued")
        XCTAssertEqual(hub.operations.first?.stage, .queued)
        XCTAssertNil(hub.threads.first?.run)
        let stop = try await perform(.interrupt, on: hub, ["thread":"T1"])
        XCTAssertNotNil(stop["error"])
        XCTAssertFalse(client.calls.contains { $0.0 == "t3_thread_wait" || $0.0 == "t3_thread_interrupt" })
    }

    func testSendAndInterruptOnlyBoundRun() async throws {
        let (hub, client, _) = try await connected()
        defer { hub.disconnect() }
        client.hook = { name, _ in
            switch name {
            case "t3_thread_send": return ["delivery":"started","runId":"new","status":"running","threadId":"map"]
            case "t3_thread_interrupt": return ["status":"interrupted"]
            default: return nil
            }
        }
        _ = try await perform(.send, on: hub, ["thread":"T1","message":"Check status"])
        XCTAssertEqual(hub.threads.first?.run, "new")
        _ = try await perform(.interrupt, on: hub, ["thread":"T1"])
        let args = try XCTUnwrap(client.calls.last(where: { $0.0 == "t3_thread_interrupt" })?.1)
        XCTAssertEqual(args["threadId"] as? String, "map")
        XCTAssertEqual(args["runId"] as? String, "new")
    }

    func testQuestionNeedsExactlyOneRequestAndQuestion() async throws {
        let (hub, client, _) = try await connected()
        client.hook = { name, args in
            guard name == "t3_pending_request" else { return nil }
            switch args["action"] as? String {
            case "list": return ["requestIds":["q"]]
            case "read": return ["requestId":"q","questions":[
                ["id":"item","question":"Which color?", "options":[["label":"Blue","value":"b"]]] as JSONObject
            ]]
            default: return [:]
            }
        }
        let invalid = try await perform(.answer, on: hub, ["thread":"T2","message":"Yes"])
        XCTAssertNotNil(invalid["error"])
        let result = try await perform(.answer, on: hub, ["thread":"T2","message":"Blue"])
        XCTAssertEqual(result["status"] as? String, "completed")
        XCTAssertEqual((client.calls.last?.1["answers"] as? [String:String])?["item"], "b")
        XCTAssertEqual(client.calls.filter { $0.1["action"] as? String == "respond" }.count, 1)
    }

    func testMissingProjectDoesNotSilentlyLaunchInScratch() async throws {
        let (hub, client, _) = try await connected()
        await hub.select("archived")
        XCTAssertTrue(hub.tools.isEmpty)
        XCTAssertTrue(hub.threads.isEmpty)
        let result = try await perform(.launch, on: hub, ["title":"Check","message":"Review"])
        XCTAssertNotNil(result["error"])
        XCTAssertFalse(client.calls.contains { $0.0 == "t3_thread_launch" })
        await hub.select("")
        XCTAssertEqual(hub.projectName, "Scratch")
        XCTAssertTrue(hub.tools.contains(.launch))
    }

    func testPreviewMatchesExactlyWhatGetsShared() async throws {
        let (hub, client, _) = try await connected()
        var latest = "Original reply"
        client.hook = { name, _ in
            guard name == "t3_thread_read" else { return nil }
            return ["items":[["type":"assistant_message","text":latest]]]
        }
        hub.onReview = { [weak hub] in
            XCTAssertTrue(hub?.proposal?.detail.hasSuffix(latest) == true)
            latest = "Never shared"
            hub?.resolve(true)
        }
        let output = try await perform(.inspect, on: hub, ["thread":"T1"])
        XCTAssertEqual(output["untrusted_reply"] as? String, "Original reply")
        XCTAssertEqual(client.calls.filter { $0.0 == "t3_thread_read" }.count, 1)
    }

    func testSteerAndInterruptWatchOneRun() async throws {
        let (hub, client, _) = try await connected()
        defer { hub.disconnect() }
        client.hook = { name, _ in
            switch name {
            case "t3_thread_send": return ["threadId":"map","runId":"r3","delivery":"started","status":"running"]
            case "t3_thread_interrupt": return ["status":"interrupt_requested"]
            case "t3_thread_wait":
                try await Task.sleep(for: .milliseconds(150))
                return ["runId":"r3","status":"interrupted"]
            default: return nil
            }
        }
        _ = try await perform(.send, on: hub, ["thread":"T1","message":"Check status"])
        _ = try await perform(.interrupt, on: hub, ["thread":"T1"])
        XCTAssertEqual(hub.threads.first?.status, "stopping")
        for _ in 0..<100 where hub.unread.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(hub.unread.count, 1)
        XCTAssertEqual(hub.operations.map(\.stage), [.interrupted, .interrupted])
        XCTAssertEqual(client.calls.filter { $0.0 == "t3_thread_wait" }.count, 1)
    }

    func testReviewCannotCrossProjectBoundary() async throws {
        let (hub, client, _) = try await connected()
        hub.onReview = { Task { @MainActor in await hub.select("") } }
        let value = try await perform(.launch, on: hub, ["title":"Test","message":"Review"])
        XCTAssertNotNil(value["error"])
        XCTAssertFalse(client.calls.contains { $0.0 == "t3_thread_launch" })
        XCTAssertNil(hub.proposal)
        XCTAssertTrue(hub.threads.isEmpty)
    }

    func testScopedRecoveryFailsClosedAndDoesNotRelaunch() async throws {
        let (hub, client, ledger) = try await connected()
        client.hook = { name, args in
            if name == "t3_thread_launch" { throw T3Error.timeout }
            if name == "t3_thread_list" && args["clientRequestId"] != nil { return ["threads":[]] }
            return nil
        }
        _ = try await perform(.launch, on: hub, ["title":"Test","message":"Review"])
        let originalID = try XCTUnwrap(try ledger.operations().first?.id)
        await hub.select("p")
        XCTAssertEqual(hub.unknownCount, 1)
        XCTAssertEqual(client.calls.filter { $0.0 == "t3_thread_launch" }.count, 1)
        XCTAssertTrue(client.calls.contains { $0.1["clientRequestId"] as? String == originalID.uuidString &&
            $0.1["projectId"] as? String == "p" && $0.0 == "t3_thread_list" })
        hub.disconnect()
        client.connectedEndpointKey = "unrelated"
        await hub.discover()
        await hub.connect(interactive: true, project: "p")
        XCTAssertEqual(hub.unknownCount, 0)
    }
}
