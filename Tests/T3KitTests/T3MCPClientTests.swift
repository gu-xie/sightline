import Foundation
import XCTest
@testable import T3Kit

private struct FixedEndpointDiscoverer: T3EndpointDiscovering {
    let endpoint: T3Endpoint
    func discoverEndpoint(timeout: TimeInterval) async throws -> T3Endpoint {
        endpoint
    }
}

private final class MCPMockState: @unchecked Sendable {
    private let lock = NSLock()
    var activeSessionID = "sess-1"
    var initializeCount = 0
    var initializedNotificationCount = 0
    var launchCallCount = 0
    var readCallCount = 0
    var forceNextSession404 = false
    var forceNextAuth401 = false
    var slowCallDelay: TimeInterval = 0
    var lastCallSessionID: String?
    var lastCallProtocolVersion: String?

    func withLock<T>(_ body: (MCPMockState) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }
}

final class T3MCPClientTests: XCTestCase {
    func testMCPFramingPaginationJSONSSEAndSanitization() async throws {
        let state = MCPMockState()
        let server = SyntheticHTTPServer { req in
            guard req.method == "POST", req.path == "/mcp" else {
                return SyntheticHTTPResponse(statusCode: 404)
            }
            guard req.header("authorization") == "Bearer test_bearer_tok_999" else {
                return SyntheticHTTPResponse(statusCode: 401)
            }
            XCTAssertTrue((req.header("accept") ?? "").contains("application/json"))
            XCTAssertTrue((req.header("accept") ?? "").contains("text/event-stream"))

            let rpc = req.jsonBody() ?? [:]
            let method = rpc["method"] as? String ?? ""
            let id = rpc["id"]

            switch method {
            case "initialize":
                let session = state.withLock { s -> String in
                    s.initializeCount += 1
                    s.activeSessionID = "sess-\(s.initializeCount)"
                    return s.activeSessionID
                }
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": [
                        "protocolVersion": "2025-06-18",
                        "capabilities": ["tools": [:]],
                        "serverInfo": ["name": "T3 Code Test", "version": "0.1.18"],
                    ],
                ], headers: ["Mcp-Session-Id": session])

            case "notifications/initialized":
                XCTAssertNil(id, "notifications/initialized MUST be a JSON-RPC notification without an id")
                state.withLock { $0.initializedNotificationCount += 1 }
                return SyntheticHTTPResponse(statusCode: 202)

            case "tools/list":
                let params = rpc["params"] as? [String: Any]
                let cursor = params?["cursor"] as? String
                if cursor == nil {
                    return .json([
                        "jsonrpc": "2.0",
                        "id": id as Any,
                        "result": [
                            "tools": [
                                [
                                    "name": "t3_thread_list",
                                    "description": "List threads",
                                    "annotations": ["readOnlyHint": true],
                                    "inputSchema": ["type": "object"],
                                ]
                            ],
                            "nextCursor": "page_2",
                        ],
                    ])
                } else {
                    XCTAssertEqual(cursor, "page_2")
                    return .json([
                        "jsonrpc": "2.0",
                        "id": id as Any,
                        "result": [
                            "tools": [
                                ["name": "t3_thread_read", "annotations": ["readOnlyHint": true]],
                                ["name": "t3_thread_launch", "description": "Start a coding thread"],
                                ["name": "t3_sse_tool"],
                                ["name": "t3_error_tool"],
                                ["name": "t3_rpc_fail"],
                            ]
                        ],
                    ])
                }

            case "tools/call":
                let params = rpc["params"] as? [String: Any]
                let toolName = params?["name"] as? String ?? ""
                let expectedSession = state.withLock { s -> String in
                    s.lastCallSessionID = req.header("mcp-session-id")
                    s.lastCallProtocolVersion = req.header("mcp-protocol-version")
                    return s.activeSessionID
                }
                XCTAssertEqual(req.header("mcp-session-id"), expectedSession)
                XCTAssertEqual(req.header("mcp-protocol-version"), "2025-06-18")

                switch toolName {
                case "t3_thread_list":
                    // Structured content with ANSI escapes + accidental bearer token echo -> must be sanitized!
                    return .json([
                        "jsonrpc": "2.0",
                        "id": id as Any,
                        "result": [
                            "structuredContent": [
                                "threads": [
                                    ["id": "thr_1", "title": "\u{1B}[32mScout\u{1B}[0m test_bearer_tok_999"],
                                ]
                            ]
                        ],
                    ])

                case "t3_thread_read":
                    // Content text JSON only (no structuredContent)
                    return .json([
                        "jsonrpc": "2.0",
                        "id": id as Any,
                        "result": [
                            "content": [
                                ["type": "text", "text": "{\"threadId\":\"thr_1\",\"status\":\"running\"}"],
                            ]
                        ],
                    ])

                case "t3_sse_tool":
                    // Real SSE stream with keepalive comment, progress notification, CRLF, and final matching response
                    let sseBody = [
                        ": keepalive",
                        "",
                        "event: message",
                        "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":50}}",
                        "",
                        "event: message",
                        "data: {\"jsonrpc\":\"2.0\",\"id\":\(id ?? 0),",
                        "data: \"result\":{\"structuredContent\":{\"streamed\":true,\"count\":3}}}",
                        "",
                        "",
                    ].joined(separator: "\r\n")
                    return .sse(sseBody)

                case "t3_error_tool":
                    return .json([
                        "jsonrpc": "2.0",
                        "id": id as Any,
                        "result": [
                            "isError": true,
                            "content": [
                                ["type": "text", "text": "\u{1B}[31mPermission denied\u{1B}[0m test_bearer_tok_999"],
                            ],
                        ],
                    ])

                case "t3_rpc_fail":
                    return .json([
                        "jsonrpc": "2.0",
                        "id": id as Any,
                        "error": ["code": -32602, "message": "Invalid params test_bearer_tok_999"],
                    ])

                default:
                    return SyntheticHTTPResponse(statusCode: 400)
                }

            default:
                return SyntheticHTTPResponse(statusCode: 400)
            }
        }
        try await server.start()
        defer { server.stop() }

        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(urlString: server.mcpURLString, isT3Connect: false)
        let store = InMemoryCredentialStore()
        try store.saveConnection(T3StoredConnection(
            endpointKey: endpoint.endpointKey,
            endpointURL: endpoint.url.absoluteString,
            isT3Connect: false,
            authMode: .oauthBearer,
            issuer: server.origin,
            tokenEndpoint: "\(server.origin)/oauth/token",
            clientID: "c1",
            accessToken: "test_bearer_tok_999",
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(3600),
            grantedScope: "orchestration:read orchestration:operate",
            savedAt: Date()
        ))
        try store.saveActiveEndpointKey(endpoint.endpointKey)

        let client = await MainActor.run {
            T3Client(
                discoverer: FixedEndpointDiscoverer(endpoint: endpoint),
                credentialStore: store
            )
        }

        let toolNames = try await client.connect(interactive: false)
        XCTAssertEqual(toolNames, ["t3_thread_list", "t3_thread_read", "t3_thread_launch", "t3_sse_tool", "t3_error_tool", "t3_rpc_fail"])
        XCTAssertEqual(state.withLock { $0.initializedNotificationCount }, 1)

        // 1. structuredContent + sanitization + secret redaction
        let listResult = try await client.call("t3_thread_list", arguments: ["allProjects": true])
        let threads = listResult["threads"] as? [[String: Any]]
        XCTAssertEqual(threads?.first?["title"] as? String, "Scout [REDACTED]")

        // 2. content text JSON fallback
        let readResult = try await client.call("t3_thread_read", arguments: ["threadId": "thr_1"])
        XCTAssertEqual(readResult["threadId"] as? String, "thr_1")
        XCTAssertEqual(readResult["status"] as? String, "running")

        // 3. SSE stream response
        let sseResult = try await client.call("t3_sse_tool", arguments: [:])
        XCTAssertEqual(sseResult["streamed"] as? Bool, true)
        XCTAssertEqual((sseResult["count"] as? NSNumber)?.intValue, 3)

        // 4. isError throws toolError with sanitized & redacted text
        do {
            _ = try await client.call("t3_error_tool", arguments: [:])
            XCTFail("Expected toolError")
        } catch let error as T3Error {
            guard case .toolError(let toolName, let message) = error else {
                XCTFail("Expected toolError, got \(error)")
                return
            }
            XCTAssertEqual(toolName, "t3_error_tool")
            XCTAssertEqual(message, "Permission denied [REDACTED]")
        }

        // 5. JSON-RPC error throws rpcError with redacted message
        do {
            _ = try await client.call("t3_rpc_fail", arguments: [:])
            XCTFail("Expected rpcError")
        } catch let error as T3Error {
            guard case .rpcError(let code, let message) = error else {
                XCTFail("Expected rpcError, got \(error)")
                return
            }
            XCTAssertEqual(code, -32602)
            XCTAssertEqual(message, "Invalid params [REDACTED]")
        }
    }

    func testSessionExpiryReinitializesWithoutAutoRetryingMutations() async throws {
        let state = MCPMockState()
        let server = SyntheticHTTPServer { req in
            let rpc = req.jsonBody() ?? [:]
            let method = rpc["method"] as? String ?? ""
            let id = rpc["id"]

            switch method {
            case "initialize":
                let session = state.withLock { s -> String in
                    s.initializeCount += 1
                    s.activeSessionID = "sess-\(s.initializeCount)"
                    return s.activeSessionID
                }
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": ["protocolVersion": "2025-06-18", "capabilities": [:], "serverInfo": ["name": "T3"]],
                ], headers: ["Mcp-Session-Id": session])

            case "notifications/initialized":
                return SyntheticHTTPResponse(statusCode: 202)

            case "tools/list":
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": [
                        "tools": [
                            ["name": "t3_thread_list", "annotations": ["readOnlyHint": true]],
                            ["name": "t3_thread_launch"], // Unannotated / mutating!
                        ]
                    ],
                ])

            case "tools/call":
                let params = rpc["params"] as? [String: Any]
                let toolName = params?["name"] as? String ?? ""

                let (should404, should401, delay) = state.withLock { s -> (Bool, Bool, TimeInterval) in
                    s.lastCallSessionID = req.header("mcp-session-id")
                    if toolName == "t3_thread_launch" { s.launchCallCount += 1 }
                    if toolName == "t3_thread_list" { s.readCallCount += 1 }
                    let f404 = s.forceNextSession404
                    s.forceNextSession404 = false
                    let f401 = s.forceNextAuth401
                    s.forceNextAuth401 = false
                    let d = s.slowCallDelay
                    s.slowCallDelay = 0
                    return (f404, f401, d)
                }

                if should401 {
                    return SyntheticHTTPResponse(statusCode: 401)
                }
                if should404 {
                    return SyntheticHTTPResponse(statusCode: 404)
                }
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": ["structuredContent": ["ok": true, "session": req.header("mcp-session-id") ?? ""]],
                ], delaySeconds: delay)

            default:
                return SyntheticHTTPResponse(statusCode: 400)
            }
        }
        try await server.start()
        defer { server.stop() }

        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(urlString: server.mcpURLString, isT3Connect: false)
        let store = InMemoryCredentialStore()
        try store.saveConnection(T3StoredConnection(
            endpointKey: endpoint.endpointKey,
            endpointURL: endpoint.url.absoluteString,
            isT3Connect: false,
            authMode: .oauthBearer,
            issuer: server.origin,
            tokenEndpoint: "\(server.origin)/oauth/token",
            clientID: "c1",
            accessToken: "tok_1",
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(3600),
            grantedScope: nil,
            savedAt: Date()
        ))
        try store.saveActiveEndpointKey(endpoint.endpointKey)

        let client = await MainActor.run {
            T3Client(
                discoverer: FixedEndpointDiscoverer(endpoint: endpoint),
                credentialStore: store,
                timeouts: T3Timeouts(
                    discoverySeconds: 2,
                    oauthHTTPSeconds: 2,
                    interactiveConsentSeconds: 5,
                    mcpInitializeSeconds: 2,
                    mcpCallSeconds: 0.4
                )
            )
        }

        _ = try await client.connect(interactive: false)
        XCTAssertEqual(state.withLock { $0.initializeCount }, 1)

        // 1. Mutating tool hits 404 session expiry -> session reinitializes, but mutation is NOT auto-retried!
        state.withLock { $0.forceNextSession404 = true }
        do {
            _ = try await client.call("t3_thread_launch", arguments: ["title": "Scout"])
            XCTFail("Expected sessionExpired(reinitialized: true)")
        } catch let error as T3Error {
            XCTAssertEqual(error, .sessionExpired(reinitialized: true))
        }
        XCTAssertEqual(state.withLock { $0.launchCallCount }, 1, "Mutation MUST NOT be auto-retried on 404")
        XCTAssertEqual(state.withLock { $0.initializeCount }, 2, "Session MUST have been reinitialized")

        // Next explicit call immediately uses the reinitialized session ("sess-2"), while redacting echoed session IDs
        let afterReinit = try await client.call("t3_thread_launch", arguments: ["title": "Scout"])
        XCTAssertEqual(state.withLock { $0.lastCallSessionID }, "sess-2")
        XCTAssertEqual(afterReinit["session"] as? String, "[REDACTED]")
        XCTAssertEqual(state.withLock { $0.launchCallCount }, 2)

        // 2. Explicitly readOnlyHint=true tool hits 404 -> reinitializes and succeeds seamlessly
        state.withLock { $0.forceNextSession404 = true }
        let readRes = try await client.call("t3_thread_list", arguments: [:])
        XCTAssertEqual(state.withLock { $0.lastCallSessionID }, "sess-3")
        XCTAssertEqual(readRes["session"] as? String, "[REDACTED]")
        XCTAssertEqual(state.withLock { $0.readCallCount }, 2)

        // 3. Timeout on mutation -> throws timeout and NEVER auto-retries!
        let beforeTimeoutCount = state.withLock { $0.launchCallCount }
        state.withLock { $0.slowCallDelay = 1.2 }
        do {
            _ = try await client.call("t3_thread_launch", arguments: ["title": "Slow"])
            XCTFail("Expected timeout")
        } catch let error as T3Error {
            XCTAssertEqual(error, .timeout)
        }
        XCTAssertEqual(state.withLock { $0.launchCallCount }, beforeTimeoutCount + 1, "Mutation MUST NOT be auto-retried on timeout")

        // 4. HTTP 401 auth expiry during tool call -> distinguished from 404, transitions state, never retries!
        let before401Count = state.withLock { $0.launchCallCount }
        state.withLock { $0.forceNextAuth401 = true }
        do {
            _ = try await client.call("t3_thread_launch", arguments: ["title": "AuthExpired"])
            XCTFail("Expected authorizationExpired")
        } catch let error as T3Error {
            XCTAssertEqual(error, .authorizationExpired)
        }
        XCTAssertEqual(state.withLock { $0.launchCallCount }, before401Count + 1)
        let finalState = await MainActor.run { client.connectionState }
        XCTAssertEqual(finalState, .authorizationExpired)
    }

    func testCLIDiscoveryViaProcessAndNoURLExposure() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("t3kit-cli-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func makeScript(name: String, body: String) throws -> String {
            let fileURL = tempDir.appendingPathComponent(name)
            try Data(body.utf8).write(to: fileURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fileURL.path)
            return fileURL.path
        }

        // 1. Valid T3 Connect JSON output
        let connectCLI = try makeScript(name: "t3-connect", body: """
        #!/bin/sh
        if [ -n "$SIGHTLINE_TEST_PRIVATE" ]; then exit 1; fi
        if [ "$1" = "mcp" ] && [ "$2" = "url" ] && [ "$3" = "--json" ] && [ "$5" = "none" ]; then
          printf '{"url":"https://my-host.t3.codes/private-segment/mcp","connect":true}\n'
          exit 0
        fi
        exit 2
        """)
        let connectDiscoverer = T3CLIEndpointDiscoverer(executablePath: connectCLI, environment: ["SIGHTLINE_TEST_PRIVATE": "sentinel"])
        let connectEndpoint = try await connectDiscoverer.discoverEndpoint(timeout: 3)
        XCTAssertEqual(connectEndpoint.connectionKind, .t3Connect)
        XCTAssertEqual(connectEndpoint.displayLabel, "T3 Connect (my-host.t3.codes)")
        XCTAssertFalse(connectEndpoint.displayLabel.contains("private-segment"))

        // 2. Insecure non-loopback HTTP -> rejected without exposing raw URL in error
        let insecureCLI = try makeScript(name: "t3-insecure", body: """
        #!/bin/sh
        printf '{"url":"http://10.0.0.5:3773/secret/mcp","connect":false}\n'
        """)
        let insecureDiscoverer = T3CLIEndpointDiscoverer(executablePath: insecureCLI)
        do {
            _ = try await insecureDiscoverer.discoverEndpoint(timeout: 3)
            XCTFail("Expected insecureEndpoint")
        } catch let error as T3Error {
            XCTAssertEqual(error, .insecureEndpoint)
            XCTAssertFalse(error.localizedDescription.contains("10.0.0.5"))
            XCTAssertFalse(error.localizedDescription.contains("secret"))
        }

        // 3. Slow hanging CLI -> bounded timeout kills process and throws discoveryTimedOut
        let slowCLI = try makeScript(name: "t3-slow", body: """
        #!/bin/sh
        sleep 5
        """)
        let slowDiscoverer = T3CLIEndpointDiscoverer(executablePath: slowCLI)
        do {
            _ = try await slowDiscoverer.discoverEndpoint(timeout: 0.4)
            XCTFail("Expected discoveryTimedOut")
        } catch let error as T3Error {
            XCTAssertEqual(error, .discoveryTimedOut)
        }
    }

    func testCallGuardsWhenDisconnectedOrWithInvalidArguments() async throws {
        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(urlString: "http://127.0.0.1:3999/mcp", isT3Connect: false)
        let client = await MainActor.run {
            T3Client(
                discoverer: FixedEndpointDiscoverer(endpoint: endpoint),
                credentialStore: InMemoryCredentialStore()
            )
        }

        do {
            _ = try await client.call("t3_thread_list", arguments: [:])
            XCTFail("Expected notConnected")
        } catch let error as T3Error {
            XCTAssertEqual(error, .notConnected)
        }

        // Verify content text fallback for JSON array and plain text
        let arrayPayload = try T3MCPTransport.extractToolCallPayload(
            result: ["content": [["type": "text", "text": "[{\"id\":\"a\"}]"]]],
            toolName: "t3_thread_list",
            secretsToRedact: []
        )
        XCTAssertEqual((arrayPayload["items"] as? [[String: Any]])?.first?["id"] as? String, "a")

        let plainPayload = try T3MCPTransport.extractToolCallPayload(
            result: ["content": [["type": "text", "text": "\u{1B}[33mplain output\u{1B}[0m"]]],
            toolName: "t3_thread_read",
            secretsToRedact: []
        )
        XCTAssertEqual(plainPayload["text"] as? String, "plain output")
    }
}
