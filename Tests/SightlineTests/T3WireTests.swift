import Foundation
import Network
import XCTest
import SightlineCore
@testable import T3Kit
@testable import Sightline

// MARK: - Loopback-Only Synthetic MCP HTTP/1.1 Server

private struct WireRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    func jsonBody() -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    }
}

private enum WireResponse: Sendable {
    case http(status: Int, headers: [String: String] = [:], body: Data = Data())
    case dropConnection

    static func json(_ object: Any, status: Int = 200, headers: [String: String] = [:]) -> WireResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        var merged = headers
        merged["Content-Type"] = "application/json"
        return .http(status: status, headers: merged, body: data)
    }

    static func sse(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> WireResponse {
        var merged = headers
        merged["Content-Type"] = "text/event-stream; charset=utf-8"
        return .http(status: status, headers: merged, body: Data(text.utf8))
    }
}

/// Minimal real TCP HTTP/1.1 stub bound strictly to `127.0.0.1` on an ephemeral port.
private final class LoopbackMCPServer: @unchecked Sendable {
    typealias Handler = @Sendable (WireRequest) -> WireResponse

    private let queue = DispatchQueue(label: "com.sightline.tests.t3wire.http")
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var handler: Handler
    private(set) var port: UInt16 = 0

    var origin: String { "http://127.0.0.1:\(port)" }
    var mcpURLString: String { "\(origin)/mcp" }

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func start() async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener

        port = try await withCheckedThrowingContinuation { continuation in
            let gate = OnceContinuation(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    gate.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        let (activeListener, activeConns): (NWListener?, [NWConnection]) = lock.withLock {
            let l = listener
            listener = nil
            let c = connections
            connections.removeAll()
            return (l, c)
        }
        activeListener?.cancel()
        for conn in activeConns { conn.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if let request = Self.parseHTTP(accumulated) {
                self.respond(to: request, on: connection)
                return
            }
            if isComplete {
                connection.cancel()
                return
            }
            self.receive(on: connection, buffer: accumulated)
        }
    }

    private func respond(to request: WireRequest, on connection: NWConnection) {
        let currentHandler = lock.withLock { handler }
        switch currentHandler(request) {
        case .dropConnection:
            connection.cancel()
        case .http(let status, let headers, let body):
            var lines = ["HTTP/1.1 \(status) \(Self.reason(for: status))"]
            for (k, v) in headers {
                lines.append("\(k): \(v)")
            }
            lines.append("Content-Length: \(body.count)")
            lines.append("Connection: close")
            lines.append("")
            lines.append("")
            var payload = Data(lines.joined(separator: "\r\n").utf8)
            payload.append(body)
            connection.send(content: payload, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private static func parseHTTP(_ data: Data) -> WireRequest? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: delimiter),
              let headerText = String(data: data[..<range.lowerBound], encoding: .utf8)
        else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }
        let expected = Int(headers["content-length"] ?? "0") ?? 0
        let available = data[range.upperBound...]
        guard available.count >= expected else { return nil }

        let path = URLComponents(string: "http://127.0.0.1" + String(parts[1]))?.path ?? String(parts[1])
        return WireRequest(
            method: String(parts[0]).uppercased(),
            path: path,
            headers: headers,
            body: Data(available.prefix(expected))
        )
    }

    private static func reason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 500: return "Internal Server Error"
        default: return "Status"
        }
    }
}

private final class OnceContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func resume(returning port: UInt16) {
        let c = lock.withLock { () -> CheckedContinuation<UInt16, Error>? in
            defer { continuation = nil }
            return continuation
        }
        c?.resume(returning: port)
    }

    func resume(throwing error: Error) {
        let c = lock.withLock { () -> CheckedContinuation<UInt16, Error>? in
            defer { continuation = nil }
            return continuation
        }
        c?.resume(throwing: error)
    }
}

// MARK: - Synthetic T3 MCP Fixture State & Discovery Stub

private final class StubEndpointDiscoverer: T3EndpointDiscovering, @unchecked Sendable {
    private let lock = NSLock()
    private var endpoint: T3Endpoint

    init(endpoint: T3Endpoint) {
        self.endpoint = endpoint
    }

    func setEndpoint(_ newEndpoint: T3Endpoint) {
        lock.withLock { endpoint = newEndpoint }
    }

    func discoverEndpoint(timeout: TimeInterval) async throws -> T3Endpoint {
        lock.withLock { endpoint }
    }
}

private struct RecordedToolCall: Sendable {
    let name: String
    let sessionID: String?
    let protocolVersion: String?
    let argumentsJSON: Data

    func arguments() -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: argumentsJSON) as? [String: Any]) ?? [:]
    }
}

/// Deterministic offline T3 MCP JSON-RPC fixture speaking real Streamable HTTP (JSON + SSE).
private final class SyntheticT3MCPFixture: @unchecked Sendable {
    static let accessToken = "sightline_wire_bearer_tok_001"
    static let grantedScope = "orchestration:read orchestration:operate"

    private let lock = NSLock()
    var sessionCounter = 0
    var activeSessionID = ""
    var initializeCount = 0
    var initializedNotifications = 0
    var toolsListRequests = 0
    var rpcMethods: [String] = []
    var toolCalls: [RecordedToolCall] = []

    // Configurable fault injection & tool catalog toggles
    var includeOptionalTools = true
    var dropNextLaunchResponse = false
    var expireSessionBeforeNextCall = false
    var failNextInitialize = false
    var waitPollCounter = 0
    var launchCounter = 0

    // Synthetic T3 server state
    var projects: [[String: Any]] = [
        ["id": "proj_alpha", "title": "Sightline", "archivedAt": NSNull(), "deletedAt": NSNull()],
        ["id": "proj_beta", "title": "Docs", "archivedAt": NSNull(), "deletedAt": NSNull()],
        ["id": "proj_archived", "title": "Old Archive", "archivedAt": "2026-11-01T00:00:00Z", "deletedAt": NSNull()],
        ["id": "proj_deleted", "title": "Deleted Repo", "archivedAt": NSNull(), "deletedAt": "2026-11-02T00:00:00Z"],
    ]

    var threadsByProject: [String: [[String: Any]]] = [
        "proj_alpha": [
            [
                "id": "thr_alpha_1",
                "projectId": "proj_alpha",
                "title": "Harden T3 wire tests",
                "status": "completed",
                "latestRunId": "run_alpha_1",
                "runtimeMode": "approval-required",
                "link": "[Harden T3 wire tests](t3-thread://v2/threads/thr_alpha_1)",
                "parentThreadId": NSNull(),
                "movedTo": NSNull(),
                "readOnly": false,
            ],
            [
                "id": "thr_alpha_sub",
                "projectId": "proj_alpha",
                "title": "Subagent worker",
                "status": "running",
                "activeRunId": "run_sub_1",
                "runtimeMode": "approval-required",
                "parentThreadId": "thr_alpha_1",
            ],
            [
                "id": "thr_alpha_readonly",
                "projectId": "proj_alpha",
                "title": "Archived snapshot",
                "status": "completed",
                "readOnly": true,
            ],
            [
                "id": "thr_alpha_moved",
                "projectId": "proj_alpha",
                "title": "Moved elsewhere",
                "status": "completed",
                "movedTo": "proj_beta",
            ],
            [
                "id": "thr_foreign",
                "projectId": "proj_beta",
                "title": "Leaked cross-project row",
                "status": "idle",
            ],
        ],
        "proj_beta": [
            [
                "id": "thr_beta_1",
                "projectId": "proj_beta",
                "title": "Update release notes",
                "status": "idle",
                "latestRunId": "run_beta_1",
                "runtimeMode": "approval-required",
                "link": "t3-thread://v2/threads/thr_beta_1",
            ],
        ],
    ]

    var launchedByClientRequestID: [String: [String: Any]] = [:]

    func withLock<T>(_ body: (SyntheticT3MCPFixture) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }

    func handle(_ request: WireRequest) -> WireResponse {
        guard request.method == "POST", request.path == "/mcp" else {
            return .http(status: 404)
        }
        guard request.header("authorization") == "Bearer \(Self.accessToken)" else {
            return .http(status: 401, headers: ["WWW-Authenticate": "Bearer error=\"invalid_token\""])
        }
        let accept = request.header("accept") ?? ""
        guard accept.contains("application/json"), accept.contains("text/event-stream") else {
            return .http(status: 406)
        }
        guard let rpc = request.jsonBody(),
              rpc["jsonrpc"] as? String == "2.0",
              let method = rpc["method"] as? String
        else {
            return .http(status: 400)
        }

        let id = rpc["id"]
        withLock { $0.rpcMethods.append(method) }

        switch method {
        case "initialize":
            let shouldFail = withLock { s -> Bool in
                if s.failNextInitialize {
                    s.failNextInitialize = false
                    return true
                }
                return false
            }
            if shouldFail {
                return .http(status: 500)
            }
            let session = withLock { s -> String in
                s.initializeCount += 1
                s.sessionCounter += 1
                s.activeSessionID = "sess-wire-\(s.sessionCounter)"
                return s.activeSessionID
            }
            return .json([
                "jsonrpc": "2.0",
                "id": id as Any,
                "result": [
                    "protocolVersion": "2025-06-18",
                    "capabilities": ["tools": ["listChanged": false]],
                    "serverInfo": ["name": "T3 Code Synthetic", "version": "0.2.0-test"],
                ],
            ], headers: ["Mcp-Session-Id": session])

        case "notifications/initialized":
            guard id == nil else { return .http(status: 400) }
            let validSession = withLock { s -> Bool in
                guard request.header("mcp-session-id") == s.activeSessionID else { return false }
                s.initializedNotifications += 1
                return true
            }
            return .http(status: validSession ? 202 : 404)

        case "tools/list":
            let validSession = withLock { request.header("mcp-session-id") == $0.activeSessionID }
            guard validSession else { return .http(status: 404) }
            let params = rpc["params"] as? [String: Any]
            let cursor = params?["cursor"] as? String
            let optional = withLock { s -> Bool in
                s.toolsListRequests += 1
                return s.includeOptionalTools
            }
            if cursor == nil {
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": [
                        "tools": [
                            ["name": "t3_project_list", "description": "List projects", "annotations": ["readOnlyHint": true]],
                            ["name": "t3_thread_list", "description": "List threads", "annotations": ["readOnlyHint": true]],
                            ["name": "t3_thread_read", "description": "Read thread transcript", "annotations": ["readOnlyHint": true]],
                            ["name": "t3_thread_wait", "description": "Wait for thread run", "annotations": ["readOnlyHint": true]],
                            ["name": "t3_environment_links", "description": "Non-voice tool", "annotations": ["readOnlyHint": true]],
                        ],
                        "nextCursor": "tools_page_2",
                    ],
                ])
            } else if cursor == "tools_page_2" {
                var page2: [[String: Any]] = [
                    ["name": "t3_thread_launch", "description": "Launch a new thread", "annotations": ["readOnlyHint": false]],
                    ["name": "t3_thread_send", "description": "Send message", "annotations": ["readOnlyHint": false]],
                ]
                if optional {
                    page2.append(["name": "t3_thread_interrupt", "description": "Interrupt active run", "annotations": ["readOnlyHint": false]])
                    page2.append(["name": "t3_pending_request", "description": "Respond to pending request", "annotations": ["readOnlyHint": false]])
                }
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": ["tools": page2],
                ])
            }
            return .http(status: 400)

        case "tools/call":
            guard let params = rpc["params"] as? [String: Any],
                  let toolName = params["name"] as? String
            else {
                return .http(status: 400)
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            let argsData = (try? JSONSerialization.data(withJSONObject: args)) ?? Data("{}".utf8)
            let sentSession = request.header("mcp-session-id")
            let sentProto = request.header("mcp-protocol-version")

            let sessionCheck: (valid: Bool, dropLaunch: Bool) = withLock { s in
                s.toolCalls.append(RecordedToolCall(
                    name: toolName,
                    sessionID: sentSession,
                    protocolVersion: sentProto,
                    argumentsJSON: argsData
                ))
                if s.expireSessionBeforeNextCall {
                    s.expireSessionBeforeNextCall = false
                    s.activeSessionID = "expired-server-side"
                }
                let valid = (sentSession == s.activeSessionID)
                let drop = valid && toolName == "t3_thread_launch" && s.dropNextLaunchResponse
                if drop { s.dropNextLaunchResponse = false }
                return (valid, drop)
            }

            guard sessionCheck.valid else {
                return .http(status: 404)
            }
            return handleToolCall(name: toolName, arguments: args, id: id, dropLaunch: sessionCheck.dropLaunch)

        default:
            return .json([
                "jsonrpc": "2.0",
                "id": id as Any,
                "error": ["code": -32601, "message": "Method not found"],
            ])
        }
    }

    private func handleToolCall(name: String, arguments: [String: Any], id: Any?, dropLaunch: Bool) -> WireResponse {
        switch name {
        case "t3_project_list":
            let list = withLock { $0.projects }
            return .json([
                "jsonrpc": "2.0",
                "id": id as Any,
                "result": ["structuredContent": ["projects": list]],
            ])

        case "t3_thread_list":
            if let reqID = arguments["clientRequestId"] as? String {
                let matched = withLock { s -> [[String: Any]] in
                    if let row = s.launchedByClientRequestID[reqID] {
                        if let pid = arguments["projectId"] as? String, row["projectId"] as? String != pid {
                            return []
                        }
                        return [row]
                    }
                    return []
                }
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": ["structuredContent": ["threads": matched]],
                ])
            }
            let pid = arguments["projectId"] as? String ?? ""
            let rows = withLock { $0.threadsByProject[pid] ?? [] }
            // Realistic MCP envelope using JSON serialized inside `content[0].text` (without structuredContent).
            let payloadData = (try? JSONSerialization.data(withJSONObject: ["threads": rows])) ?? Data("{}".utf8)
            let payloadText = String(decoding: payloadData, as: UTF8.self)
            return .json([
                "jsonrpc": "2.0",
                "id": id as Any,
                "result": [
                    "content": [["type": "text", "text": payloadText]],
                ],
            ])

        case "t3_thread_read":
            let threadID = arguments["threadId"] as? String ?? ""
            let replyText = "\u{1B}[32mChecks passed\u{1B}[0m token=\(Self.accessToken)"
            return .json([
                "jsonrpc": "2.0",
                "id": id as Any,
                "result": [
                    "structuredContent": [
                        "thread": [
                            "id": threadID,
                            "title": "Scratch thread",
                            "status": "completed",
                            "runtimeMode": "approval-required",
                        ],
                        "items": [
                            ["type": "user_message", "createdBy": "agent", "text": "Internal prompt"],
                            ["type": "assistant_message", "text": replyText],
                        ],
                    ],
                ],
            ])

        case "t3_thread_launch":
            let created: (threadID: String, runID: String, link: String) = withLock { s in
                s.launchCounter += 1
                let threadID = "thr_launched_\(s.launchCounter)"
                let runID = "run_launched_\(s.launchCounter)"
                let title = arguments["title"] as? String ?? "Untitled"
                let projectID = arguments["projectId"] as? String ?? ""
                let link = "[\(title)](t3-thread://v2/threads/\(threadID))"
                let row: [String: Any] = [
                    "id": threadID,
                    "projectId": projectID,
                    "title": title,
                    "status": "running",
                    "activeRunId": runID,
                    "latestRunId": runID,
                    "runtimeMode": arguments["runtimeMode"] as? String ?? "approval-required",
                    "link": link,
                    "parentThreadId": NSNull(),
                    "movedTo": NSNull(),
                    "readOnly": false,
                ]
                if !projectID.isEmpty {
                    s.threadsByProject[projectID, default: []].insert(row, at: 0)
                }
                if let clientReqID = arguments["clientRequestId"] as? String {
                    s.launchedByClientRequestID[clientReqID] = row
                }
                return (threadID, runID, link)
            }
            if dropLaunch {
                // Simulate server committing the launch and losing the TCP connection before replying.
                return .dropConnection
            }
            return .json([
                "jsonrpc": "2.0",
                "id": id as Any,
                "result": [
                    "structuredContent": [
                        "threadId": created.threadID,
                        "runId": created.runID,
                        "status": "running",
                        "link": created.link,
                    ],
                ],
            ])

        case "t3_thread_wait":
            let threadID = arguments["threadId"] as? String ?? ""
            let runID = arguments["runId"] as? String ?? ""
            let poll = withLock { s -> Int in
                s.waitPollCounter += 1
                return s.waitPollCounter
            }
            if poll == 1 {
                // First long-poll times out while still running -> watcher must re-poll cleanly.
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": [
                        "structuredContent": [
                            "timedOut": true,
                            "runId": runID,
                            "status": "running",
                        ],
                    ],
                ])
            }
            // Mark completed in fixture state and return over real Streamable HTTP SSE framing.
            withLock { s in
                for key in s.threadsByProject.keys {
                    if let idx = s.threadsByProject[key]?.firstIndex(where: { $0["id"] as? String == threadID }) {
                        s.threadsByProject[key]?[idx]["status"] = "completed"
                        s.threadsByProject[key]?[idx]["activeRunId"] = NSNull()
                    }
                }
            }
            let rpcID = (id as? NSNumber)?.intValue ?? 0
            let sseBody = [
                ": keepalive",
                "",
                "event: message",
                "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":90}}",
                "",
                "event: message",
                "data: {\"jsonrpc\":\"2.0\",\"id\":\(rpcID),\"result\":{\"structuredContent\":{\"timedOut\":false,\"resultRun\":{\"runId\":\"\(runID)\",\"status\":\"completed\"}}}}",
                "",
                "",
            ].joined(separator: "\r\n")
            return .sse(sseBody)

        default:
            return .json([
                "jsonrpc": "2.0",
                "id": id as Any,
                "result": [
                    "isError": true,
                    "content": [["type": "text", "text": "Unhandled synthetic tool: \(name)"]],
                ],
            ])
        }
    }
}

// MARK: - ThreadHub <-> T3Client Real HTTP/MCP Integration Tests

@MainActor
final class T3WireTests: XCTestCase {
    @MainActor
    private struct WireRig {
        let server: LoopbackMCPServer
        let fixture: SyntheticT3MCPFixture
        let discoverer: StubEndpointDiscoverer
        let store: InMemoryCredentialStore
        let client: T3Client
        let ledger: Ledger
        let hub: ThreadHub
        let endpoint: T3Endpoint

        func tearDown() {
            hub.disconnect()
            server.stop()
        }
    }

    private func makeRig(
        prestoreCredentials: Bool = true,
        includeOptionalTools: Bool = true
    ) async throws -> WireRig {
        let fixture = SyntheticT3MCPFixture()
        fixture.includeOptionalTools = includeOptionalTools
        let server = LoopbackMCPServer { req in fixture.handle(req) }
        try await server.start()

        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(
            urlString: server.mcpURLString,
            isT3Connect: false
        )
        let store = InMemoryCredentialStore()
        if prestoreCredentials {
            try store.saveConnection(T3StoredConnection(
                endpointKey: endpoint.endpointKey,
                endpointURL: endpoint.url.absoluteString,
                isT3Connect: false,
                authMode: .oauthBearer,
                issuer: server.origin,
                tokenEndpoint: "\(server.origin)/oauth/token",
                clientID: "wire-test-client",
                accessToken: SyntheticT3MCPFixture.accessToken,
                refreshToken: "wire_refresh_tok_001",
                expiresAt: Date().addingTimeInterval(3600),
                grantedScope: SyntheticT3MCPFixture.grantedScope,
                savedAt: Date()
            ))
            try store.saveActiveEndpointKey(endpoint.endpointKey)
        }

        let discoverer = StubEndpointDiscoverer(endpoint: endpoint)
        let timeouts = T3Timeouts(
            discoverySeconds: 2,
            oauthHTTPSeconds: 2,
            interactiveConsentSeconds: 5,
            mcpInitializeSeconds: 3,
            mcpCallSeconds: 5
        )
        let client = T3Client(
            discoverer: discoverer,
            credentialStore: store,
            timeouts: timeouts
        )
        let ledger = try Ledger()
        let hub = ThreadHub(client: client, ledger: ledger)
        return WireRig(
            server: server,
            fixture: fixture,
            discoverer: discoverer,
            store: store,
            client: client,
            ledger: ledger,
            hub: hub,
            endpoint: endpoint
        )
    }

    private func perform(
        _ tool: VoiceTool,
        on hub: ThreadHub,
        args: [String: String],
        preferences: Preferences = Preferences()
    ) async throws -> JSONObject {
        let data = try JSONEncoder().encode(args)
        let call = ToolCall(
            id: UUID().uuidString,
            name: tool.rawValue,
            arguments: String(decoding: data, as: UTF8.self)
        )
        return await hub.execute(call, preferences: preferences, permitted: { true })
    }

    private func eventually(
        timeout: Duration = .seconds(5),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    // 1. Handshake, paginated tools/list, realistic JSON/text/sanitized envelopes, and project selection
    func testToolsListEnvelopesSanitizationAndProjectSelection() async throws {
        let rig = try await makeRig(includeOptionalTools: false)
        defer { rig.tearDown() }

        await rig.hub.discover()
        XCTAssertEqual(rig.hub.endpoint, "Local (127.0.0.1:\(rig.server.port))")

        await rig.hub.connect(interactive: true, project: "proj_alpha")
        XCTAssertTrue(rig.hub.connected)
        XCTAssertEqual(rig.hub.access, SyntheticT3MCPFixture.grantedScope)
        XCTAssertEqual(rig.hub.projectName, "Sightline")

        // Verify real MCP Streamable HTTP handshake order and paginated tools/list
        let methods = rig.fixture.withLock { $0.rpcMethods }
        XCTAssertEqual(Array(methods.prefix(4)), ["initialize", "notifications/initialized", "tools/list", "tools/list"])
        XCTAssertEqual(rig.fixture.withLock { $0.initializedNotifications }, 1)
        XCTAssertEqual(rig.fixture.withLock { $0.toolsListRequests }, 2)

        // Optional tools omitted in page 2 -> accurately excluded from VoiceTool exposure
        XCTAssertEqual(Set(rig.hub.tools), [.list, .inspect, .launch, .send])

        // Archived and deleted projects are excluded
        XCTAssertEqual(rig.hub.projects, [
            Project(id: "proj_alpha", name: "Sightline"),
            Project(id: "proj_beta", name: "Docs"),
        ])

        // Verify deterministic t3_project_list and t3_thread_list wire arguments
        let projectListCall = try XCTUnwrap(rig.fixture.withLock { $0.toolCalls.first { $0.name == "t3_project_list" } })
        XCTAssertEqual((projectListCall.arguments()["limit"] as? NSNumber)?.intValue, 100)
        let threadListCall = try XCTUnwrap(rig.fixture.withLock { $0.toolCalls.first { $0.name == "t3_thread_list" } })
        XCTAssertEqual(threadListCall.arguments()["projectId"] as? String, "proj_alpha")
        XCTAssertEqual((threadListCall.arguments()["limit"] as? NSNumber)?.intValue, 20)
        XCTAssertEqual(threadListCall.arguments()["includeSubagents"] as? Bool, false)

        // Realistic thread list filtering: subagent, readOnly, movedTo, and cross-project rows dropped
        XCTAssertEqual(rig.hub.threads.count, 1)
        let alphaRow = try XCTUnwrap(rig.hub.threads.first)
        XCTAssertEqual(alphaRow.id, "thr_alpha_1")
        XCTAssertEqual(alphaRow.alias, "T1")
        XCTAssertEqual(alphaRow.run, "run_alpha_1")
        XCTAssertEqual(alphaRow.link, URL(string: "t3-thread://v2/threads/thr_alpha_1"))

        // Inspect thread over real wire: ANSI stripped + bearer token redacted before review preview & return
        rig.hub.onReview = { [weak hub = rig.hub] in
            XCTAssertEqual(hub?.proposal?.detail.contains(SyntheticT3MCPFixture.accessToken), false)
            XCTAssertEqual(hub?.proposal?.detail.contains("Checks passed token=[REDACTED]"), true)
            hub?.resolve(true)
        }
        let inspected = try await perform(.inspect, on: rig.hub, args: ["thread": "T1"])
        XCTAssertEqual(inspected["untrusted_reply"] as? String, "Checks passed token=[REDACTED]")

        // Switch project -> re-lists only proj_beta and issues fresh non-reused alias (T2)
        await rig.hub.select("proj_beta")
        XCTAssertEqual(rig.hub.projectName, "Docs")
        XCTAssertEqual(rig.hub.threads.count, 1)
        XCTAssertEqual(rig.hub.threads.first?.id, "thr_beta_1")
        XCTAssertEqual(rig.hub.threads.first?.alias, "T2")
        XCTAssertEqual(rig.hub.threads.first?.link, URL(string: "t3-thread://v2/threads/thr_beta_1"))
        let staleAlias = try await perform(.inspect, on: rig.hub, args: ["thread": "T1"])
        XCTAssertNotNil(staleAlias["error"])

        // Select archived/unavailable project -> fails closed, exposes no tools, refuses launch without wire call
        await rig.hub.select("proj_archived")
        XCTAssertEqual(rig.hub.projectName, "Project unavailable")
        XCTAssertTrue(rig.hub.tools.isEmpty)
        XCTAssertTrue(rig.hub.threads.isEmpty)
        let blocked = try await perform(.launch, on: rig.hub, args: ["title": "Nope", "message": "Do not send"])
        XCTAssertNotNil(blocked["error"])
        XCTAssertFalse(rig.fixture.withLock { $0.toolCalls.contains { $0.name == "t3_thread_launch" } })

        // Select Scratch -> must never query t3_thread_list(allProjects: true)
        let listCountBeforeScratch = rig.fixture.withLock { $0.toolCalls.filter { $0.name == "t3_thread_list" }.count }
        await rig.hub.select("")
        XCTAssertEqual(rig.hub.projectName, "Scratch")
        XCTAssertTrue(rig.hub.tools.contains(.launch))
        XCTAssertTrue(rig.hub.tools.contains(.list))
        let listCountAfterScratch = rig.fixture.withLock { $0.toolCalls.filter { $0.name == "t3_thread_list" }.count }
        XCTAssertEqual(listCountBeforeScratch, listCountAfterScratch)
    }

    // 2. Supervised launch decline/confirm + deterministic wire request + SSE watcher completion
    func testSupervisedLaunchDeclineConfirmAndWatcherCompletion() async throws {
        let rig = try await makeRig()
        defer { rig.tearDown() }

        await rig.hub.discover()
        await rig.hub.connect(interactive: true, project: "proj_alpha")
        XCTAssertTrue(rig.hub.connected)

        // A. Decline supervised launch: proposal presented, zero launch wire calls, empty ledger
        rig.hub.onReview = { [weak hub = rig.hub] in
            XCTAssertEqual(hub?.proposal?.action, "Start")
            XCTAssertEqual(hub?.proposal?.target, "Sightline")
            XCTAssertEqual(rig.fixture.withLock { $0.toolCalls.contains { $0.name == "t3_thread_launch" } }, false)
            hub?.resolve(false)
        }
        let declined = try await perform(
            .launch,
            on: rig.hub,
            args: ["title": "Declined task", "message": "Should never leave localhost client"]
        )
        XCTAssertEqual(declined["error"] as? String, "Action not authorized. Do not retry.")
        XCTAssertNil(rig.hub.proposal)
        XCTAssertTrue(try rig.ledger.operations().isEmpty)
        XCTAssertEqual(rig.fixture.withLock { $0.toolCalls.filter { $0.name == "t3_thread_launch" }.count }, 0)

        // B. Confirm supervised launch: deterministic wire payload + multi-poll SSE watcher completion
        var updateCallbacks = 0
        rig.hub.onUpdate = { updateCallbacks += 1 }
        rig.hub.onReview = { [weak hub = rig.hub] in
            XCTAssertTrue(hub?.proposal?.detail.contains("New worktree from origin/main") == true)
            hub?.resolve(true)
        }

        var prefs = Preferences()
        prefs.worktree = true
        prefs.base = "origin/main"
        let launched = try await perform(
            .launch,
            on: rig.hub,
            args: ["title": "Verify wire", "message": "Run deterministic wire checks"],
            preferences: prefs
        )
        XCTAssertEqual(launched["status"] as? String, "running")

        let op = try XCTUnwrap(rig.hub.operations.first)
        XCTAssertEqual(op.kind, .launch)
        XCTAssertEqual(op.threadID, "thr_launched_1")
        XCTAssertEqual(op.runID, "run_launched_1")

        // Verify exact deterministic launch request on the real HTTP/MCP wire
        let launchCall = try XCTUnwrap(rig.fixture.withLock { $0.toolCalls.first { $0.name == "t3_thread_launch" } })
        XCTAssertEqual(launchCall.sessionID, "sess-wire-1")
        XCTAssertEqual(launchCall.protocolVersion, "2025-06-18")
        let launchArgs = launchCall.arguments()
        XCTAssertEqual(launchArgs["projectId"] as? String, "proj_alpha")
        XCTAssertEqual(launchArgs["title"] as? String, "Verify wire")
        XCTAssertEqual(launchArgs["message"] as? String, "Run deterministic wire checks")
        XCTAssertEqual(launchArgs["runtimeMode"] as? String, "approval-required")
        XCTAssertEqual(launchArgs["clientRequestId"] as? String, op.id.uuidString)
        let strategy = try XCTUnwrap(launchArgs["workspaceStrategy"] as? [String: Any])
        XCTAssertEqual(strategy["type"] as? String, "worktree")
        XCTAssertEqual(strategy["baseRef"] as? String, "origin/main")
        XCTAssertEqual(strategy["startFromOrigin"] as? Bool, true)

        // Wait for watcher: poll 1 timedOut=true -> poll 2 SSE resultRun.status=completed
        try await eventually { rig.hub.operations.first?.stage == .completed }

        XCTAssertEqual(updateCallbacks, 1)
        XCTAssertEqual(rig.hub.unread.count, 1)
        XCTAssertEqual(rig.hub.threads.first(where: { $0.id == "thr_launched_1" })?.status, "completed")
        XCTAssertEqual(try rig.ledger.operations().first?.stage, .completed)

        let waitCalls = rig.fixture.withLock { $0.toolCalls.filter { $0.name == "t3_thread_wait" } }
        XCTAssertEqual(waitCalls.count, 2)
        let firstWaitArgs = try XCTUnwrap(waitCalls.first?.arguments())
        XCTAssertEqual(firstWaitArgs["threadId"] as? String, "thr_launched_1")
        XCTAssertEqual(firstWaitArgs["runId"] as? String, "run_launched_1")
        XCTAssertEqual((firstWaitArgs["timeoutMs"] as? NSNumber)?.intValue, 20_000)
        XCTAssertEqual(firstWaitArgs["untilDelegatedWorkSettled"] as? Bool, true)

        rig.hub.markRead()
        XCTAssertTrue(rig.hub.unread.isEmpty)
        XCTAssertEqual(try rig.ledger.operations().first?.unread, false)
    }

    // 3. Uncertain mutation via lost TCP response -> no auto-retry -> scoped clientRequestId recovery -> completion
    func testLostLaunchResponseJournaledUnknownAndRecoveredWithoutRelaunch() async throws {
        let rig = try await makeRig()
        defer { rig.tearDown() }

        await rig.hub.discover()
        await rig.hub.connect(interactive: true, project: "proj_alpha")
        rig.hub.onReview = { [weak hub = rig.hub] in hub?.resolve(true) }

        // Server commits the launch, then drops the TCP socket before sending any HTTP bytes
        rig.fixture.withLock { $0.dropNextLaunchResponse = true }

        let result = try await perform(
            .launch,
            on: rig.hub,
            args: ["title": "Lost reply launch", "message": "Verify no duplicate launch on dropped socket"]
        )
        XCTAssertEqual(
            result["error"] as? String,
            "Outcome uncertain. Check T3 before retrying. Do not repeat this action."
        )
        XCTAssertTrue(rig.hub.connected)
        XCTAssertEqual(rig.hub.unknownCount, 1)
        XCTAssertEqual(rig.hub.operations.first?.stage, .unknown)

        let originalOpID = try XCTUnwrap(try rig.ledger.operations().first?.id)
        XCTAssertEqual(try rig.ledger.operations().first?.stage, .unknown)
        XCTAssertEqual(rig.fixture.withLock { $0.toolCalls.filter { $0.name == "t3_thread_launch" }.count }, 1)

        // Re-selecting the project runs scoped clientRequestId recovery over real HTTP/MCP and resumes watching
        await rig.hub.select("proj_alpha")

        let recoveryCall = try XCTUnwrap(rig.fixture.withLock { s in
            s.toolCalls.first {
                $0.name == "t3_thread_list" && ($0.arguments()["clientRequestId"] as? String) == originalOpID.uuidString
            }
        })
        XCTAssertEqual(recoveryCall.arguments()["projectId"] as? String, "proj_alpha")

        try await eventually { rig.hub.operations.first(where: { $0.id == originalOpID })?.stage == .completed }

        XCTAssertEqual(rig.hub.unknownCount, 0)
        XCTAssertEqual(rig.hub.operations.first(where: { $0.id == originalOpID })?.threadID, "thr_launched_1")
        XCTAssertEqual(rig.fixture.withLock { $0.toolCalls.filter { $0.name == "t3_thread_launch" }.count }, 1)
    }

    // 4. MCP session 404 on mutation reinitializes without retrying mutation; subsequent read-only 404 replays seamlessly
    func testMCPSession404ReinitializesWithoutRetryingMutationAndReplaysReadOnly() async throws {
        let rig = try await makeRig()
        defer { rig.tearDown() }

        await rig.hub.discover()
        await rig.hub.connect(interactive: true, project: "proj_alpha")
        rig.hub.onReview = { [weak hub = rig.hub] in hub?.resolve(true) }
        XCTAssertEqual(rig.fixture.withLock { $0.initializeCount }, 1)

        // Expire sess-wire-1 right before a mutating t3_thread_launch
        rig.fixture.withLock { $0.expireSessionBeforeNextCall = true }

        let launchResult = try await perform(
            .launch,
            on: rig.hub,
            args: ["title": "Session 404 launch", "message": "Must not auto-retry across 404"]
        )
        XCTAssertEqual(launchResult["error"] as? String, "Review this request in T3 Code.")
        XCTAssertTrue(rig.hub.connected, "ThreadHub should remain connected when T3Client reinitialized the MCP session")
        XCTAssertEqual(rig.fixture.withLock { $0.initializeCount }, 2)
        XCTAssertEqual(rig.fixture.withLock { $0.initializedNotifications }, 2)
        XCTAssertEqual(
            rig.fixture.withLock { $0.toolCalls.filter { $0.name == "t3_thread_launch" }.count },
            1,
            "Mutating t3_thread_launch MUST NOT be replayed after HTTP 404 session expiry"
        )
        XCTAssertEqual(try rig.ledger.operations().first?.stage, .failed)

        // Expire sess-wire-2 before a read-only list_threads -> T3Client reinitializes to sess-wire-3 and replays once
        rig.fixture.withLock { $0.expireSessionBeforeNextCall = true }
        let listed = try await perform(.list, on: rig.hub, args: [:])
        let threads = try XCTUnwrap(listed["threads"] as? [JSONObject])
        XCTAssertEqual(threads.count, 1)
        XCTAssertEqual(threads.first?["thread"] as? String, "T1")
        XCTAssertEqual(rig.fixture.withLock { $0.initializeCount }, 3)

        let lastListCall = try XCTUnwrap(rig.fixture.withLock { $0.toolCalls.last { $0.name == "t3_thread_list" } })
        XCTAssertEqual(lastListCall.sessionID, "sess-wire-3")
    }

    // 5. Non-interactive reconnect honors saved endpoint binding and blocks silent endpoint changes
    func testNonInteractiveReconnectGuardsEndpointChange() async throws {
        let rig = try await makeRig()
        defer { rig.tearDown() }

        await rig.hub.discover()
        await rig.hub.connect(interactive: false, project: "proj_alpha")
        XCTAssertTrue(rig.hub.connected)
        XCTAssertEqual(rig.hub.projectName, "Sightline")

        // Create a second hub sharing the same in-memory credential store while discovery reports a different endpoint
        let alternateEndpoint = try T3EndpointPolicy.validateMCPEndpoint(
            urlString: "http://127.0.0.1:\(rig.server.port)/other-mcp",
            isT3Connect: false
        )
        rig.discoverer.setEndpoint(alternateEndpoint)
        let client2 = T3Client(discoverer: rig.discoverer, credentialStore: rig.store)
        let hub2 = ThreadHub(client: client2, ledger: try Ledger())
        defer { hub2.disconnect() }

        await hub2.discover()
        await hub2.connect(interactive: false, project: "proj_alpha")
        XCTAssertFalse(hub2.connected)
        XCTAssertEqual(hub2.message?.contains("changed"), true)
    }

    // 6. Failed MCP session reinit after 404 disconnects ThreadHub without retrying mutation and allows clean reconnect
    func testSession404ReinitFailureDisconnectsAndAllowsReconnect() async throws {
        let rig = try await makeRig()
        defer { rig.tearDown() }

        await rig.hub.discover()
        await rig.hub.connect(interactive: true, project: "proj_alpha")
        rig.hub.onReview = { [weak hub = rig.hub] in hub?.resolve(true) }

        rig.fixture.withLock {
            $0.expireSessionBeforeNextCall = true
            $0.failNextInitialize = true
        }

        let failed = try await perform(
            .launch,
            on: rig.hub,
            args: ["title": "Failed reinit launch", "message": "Disconnect cleanly when 404 reinit fails"]
        )
        XCTAssertEqual(failed["error"] as? String, "Review this request in T3 Code.")
        XCTAssertFalse(rig.hub.connected)
        XCTAssertTrue(rig.hub.tools.isEmpty)
        XCTAssertEqual(rig.client.connectionState, .sessionExpired)
        XCTAssertEqual(rig.fixture.withLock { $0.toolCalls.filter { $0.name == "t3_thread_launch" }.count }, 1)
        XCTAssertEqual(try rig.ledger.operations().first?.stage, .failed)

        // Reconnect interactively once server recovers -> restores session and reloads ledger cleanly
        await rig.hub.connect(interactive: true, project: "proj_alpha")
        XCTAssertTrue(rig.hub.connected)
        XCTAssertEqual(rig.hub.unknownCount, 0)
        XCTAssertEqual(rig.hub.operations.first?.stage, .failed)
    }
}
