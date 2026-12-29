import Darwin
import Foundation
import Network
import Security
import XCTest
@testable import T3Kit

/// Spy credential store that counts all reads/writes and can inject Keychain failures on delete.
private final class SpyCredentialStore: T3CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private let inner = InMemoryCredentialStore()
    var readCount = 0
    var writeCount = 0
    var deleteAllFailureStatus: Int32?

    func snapshotCounts() -> (reads: Int, writes: Int) {
        lock.withLock { (readCount, writeCount) }
    }

    func saveActiveEndpointKey(_ key: String) throws {
        lock.withLock { writeCount += 1 }
        try inner.saveActiveEndpointKey(key)
    }

    func loadActiveEndpointKey() throws -> String? {
        lock.withLock { readCount += 1 }
        return try inner.loadActiveEndpointKey()
    }

    func saveConnection(_ connection: T3StoredConnection) throws {
        lock.withLock { writeCount += 1 }
        try inner.saveConnection(connection)
    }

    func loadConnection(forEndpointKey key: String) throws -> T3StoredConnection? {
        lock.withLock { readCount += 1 }
        return try inner.loadConnection(forEndpointKey: key)
    }

    func deleteConnection(forEndpointKey key: String) throws {
        try inner.deleteConnection(forEndpointKey: key)
    }

    func deleteAll() throws {
        if let status = lock.withLock({ deleteAllFailureStatus }) {
            throw T3Error.keychainError(status: status)
        }
        try inner.deleteAll()
    }
}

private final class ScriptedDiscoverer: T3EndpointDiscovering, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [(delay: TimeInterval, endpoint: T3Endpoint)]

    init(_ responses: [(delay: TimeInterval, endpoint: T3Endpoint)]) {
        self.responses = responses
    }

    func discoverEndpoint(timeout: TimeInterval) async throws -> T3Endpoint {
        let next = lock.withLock { () -> (delay: TimeInterval, endpoint: T3Endpoint) in
            if responses.count > 1 {
                return responses.removeFirst()
            }
            return responses[0]
        }
        if next.delay > 0 {
            try await Task.sleep(nanoseconds: UInt64(next.delay * 1_000_000_000))
        }
        return next.endpoint
    }
}

private final class ReliabilityMockState: @unchecked Sendable {
    private let lock = NSLock()
    var initializeCount = 0
    var initializedNotificationCount = 0
    var activeSessionID = "sess-init-0"
    var expiredSessions = Set<String>()
    var readCalls = 0
    var launchCalls = 0
    var initializeDelay: TimeInterval = 0
    var force401 = false
    var chunksSentAfterClientClosed = false

    func withLock<T>(_ body: (ReliabilityMockState) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }
}

final class T3ReliabilityHardeningTests: XCTestCase {

    // MARK: - Item (1): T3Client Races, Coalescing, 401, Keychain, connectedEndpointKey, Redaction

    func testNoKeychainReadOnInitAndConnectedEndpointKeyLifecycle() async throws {
        let server = SyntheticHTTPServer { req in
            let rpc = req.jsonBody() ?? [:]
            switch rpc["method"] as? String {
            case "initialize":
                return .json([
                    "jsonrpc": "2.0",
                    "id": rpc["id"] as Any,
                    "result": ["protocolVersion": "2025-06-18", "capabilities": [:], "serverInfo": ["name": "T3"]],
                ], headers: ["Mcp-Session-Id": "sess_key_1"])
            case "notifications/initialized":
                return SyntheticHTTPResponse(statusCode: 202)
            case "tools/list":
                return .json(["jsonrpc": "2.0", "id": rpc["id"] as Any, "result": ["tools": [["name": "t3_thread_list"]]]])
            default:
                return SyntheticHTTPResponse(statusCode: 400)
            }
        }
        try await server.start()
        defer { server.stop() }

        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(urlString: server.mcpURLString, isT3Connect: false)
        let spy = SpyCredentialStore()
        try spy.saveConnection(T3StoredConnection(
            endpointKey: endpoint.endpointKey,
            endpointURL: endpoint.url.absoluteString,
            isT3Connect: false,
            authMode: .oauthBearer,
            issuer: server.origin,
            tokenEndpoint: "\(server.origin)/oauth/token",
            clientID: "c1",
            accessToken: "tok_no_init_read",
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(3600),
            grantedScope: "orchestration:read",
            savedAt: Date()
        ))
        try spy.saveActiveEndpointKey(endpoint.endpointKey)

        // Reset baseline after fixture setup
        let baselineReads = spy.snapshotCounts().reads

        let client = await MainActor.run {
            T3Client(
                discoverer: ScriptedDiscoverer([(0, endpoint)]),
                credentialStore: spy
            )
        }

        // Reading observable properties on init MUST NOT touch Keychain!
        let initialSnapshot = await MainActor.run {
            (client.isConnected, client.connectedEndpointKey, client.hasSavedConnection, client.hasUnconfirmedEndpointChange)
        }
        XCTAssertFalse(initialSnapshot.0)
        XCTAssertNil(initialSnapshot.1)
        XCTAssertFalse(initialSnapshot.2)
        XCTAssertFalse(initialSnapshot.3)
        XCTAssertEqual(spy.snapshotCounts().reads, baselineReads, "T3Client.init() must not read Keychain")

        // Explicit connect reads Keychain and exposes connectedEndpointKey
        _ = try await client.connect(interactive: false)
        XCTAssertGreaterThan(spy.snapshotCounts().reads, baselineReads)
        let connectedKey = await MainActor.run { client.connectedEndpointKey }
        XCTAssertEqual(connectedKey, endpoint.endpointKey)

        // Disconnect clears connectedEndpointKey
        await MainActor.run { client.disconnect() }
        let afterDisconnectKey = await MainActor.run { client.connectedEndpointKey }
        XCTAssertNil(afterDisconnectKey)
    }

    func testOverlappingDiscoverAndConnectInvalidateStaleAttempts() async throws {
        let epSlow = try T3EndpointPolicy.validateMCPEndpoint(urlString: "http://127.0.0.1:4101/mcp", isT3Connect: false)
        let epFast = try T3EndpointPolicy.validateMCPEndpoint(urlString: "http://127.0.0.1:4102/mcp", isT3Connect: false)

        // 1. Overlapping discover(): slow discovery #1 must not overwrite fast discovery #2
        let discoverer = ScriptedDiscoverer([
            (0.25, epSlow),
            (0.01, epFast),
        ])
        let client = await MainActor.run {
            T3Client(discoverer: discoverer, credentialStore: InMemoryCredentialStore())
        }

        let slowTask = Task { try await client.discover() }
        try await Task.sleep(nanoseconds: 30_000_000)
        let fastLabel = try await client.discover()
        XCTAssertEqual(fastLabel, epFast.displayLabel)

        do {
            _ = try await slowTask.value
            XCTFail("Expected stale discover() to be invalidated with authorizationCancelled")
        } catch let error as T3Error {
            XCTAssertEqual(error, .authorizationCancelled)
        }

        let afterDiscover = await MainActor.run { (client.discoveredLabel, client.connectionState) }
        XCTAssertEqual(afterDiscover.0, epFast.displayLabel)
        XCTAssertEqual(afterDiscover.1, .disconnected)

        // 2. Overlapping connect(): slow connect #1 must not overwrite fast connect #2
        let slowConnectState = ReliabilityMockState()
        let server = SyntheticHTTPServer { req in
            let rpc = req.jsonBody() ?? [:]
            switch rpc["method"] as? String {
            case "initialize":
                let (count, delay) = slowConnectState.withLock { s -> (Int, TimeInterval) in
                    s.initializeCount += 1
                    let d = (s.initializeCount == 1) ? 0.35 : 0.0
                    return (s.initializeCount, d)
                }
                return .json([
                    "jsonrpc": "2.0",
                    "id": rpc["id"] as Any,
                    "result": ["protocolVersion": "2025-06-18", "capabilities": [:], "serverInfo": ["name": "S\(count)"]],
                ], headers: ["Mcp-Session-Id": "sess-race-\(count)"], delaySeconds: delay)
            case "notifications/initialized":
                return SyntheticHTTPResponse(statusCode: 202)
            case "tools/list":
                return .json(["jsonrpc": "2.0", "id": rpc["id"] as Any, "result": ["tools": [["name": "t3_thread_list"]]]])
            default:
                return SyntheticHTTPResponse(statusCode: 400)
            }
        }
        try await server.start()
        defer { server.stop() }

        let ep = try T3EndpointPolicy.validateMCPEndpoint(urlString: server.mcpURLString, isT3Connect: false)
        let store = InMemoryCredentialStore()
        try store.saveConnection(T3StoredConnection(
            endpointKey: ep.endpointKey,
            endpointURL: ep.url.absoluteString,
            isT3Connect: false,
            authMode: .none,
            issuer: nil,
            tokenEndpoint: nil,
            clientID: nil,
            accessToken: nil,
            refreshToken: nil,
            expiresAt: nil,
            grantedScope: nil,
            savedAt: Date()
        ))
        try store.saveActiveEndpointKey(ep.endpointKey)

        let raceClient = await MainActor.run {
            T3Client(discoverer: ScriptedDiscoverer([(0, ep)]), credentialStore: store)
        }

        let slowConnect = Task { try await raceClient.connect(interactive: false) }
        try await Task.sleep(nanoseconds: 50_000_000)
        let tools = try await raceClient.connect(interactive: false)
        XCTAssertEqual(tools, ["t3_thread_list"])

        do {
            _ = try await slowConnect.value
            XCTFail("Expected earlier overlapping connect() to be invalidated")
        } catch let error as T3Error {
            XCTAssertEqual(error, .authorizationCancelled)
        }

        let finalSnapshot = await MainActor.run { (raceClient.connectionState, raceClient.serverInfo?.name, raceClient.connectedEndpointKey) }
        XCTAssertEqual(finalSnapshot.0, .connected)
        XCTAssertEqual(finalSnapshot.1, "S2")
        XCTAssertEqual(finalSnapshot.2, ep.endpointKey)
    }

    func testSimultaneous404SessionReinitCoalescesAndNeverRetriesMutations() async throws {
        let state = ReliabilityMockState()
        let server = SyntheticHTTPServer { req in
            let rpc = req.jsonBody() ?? [:]
            let method = rpc["method"] as? String ?? ""
            let id = rpc["id"]

            switch method {
            case "initialize":
                let (session, delay) = state.withLock { s -> (String, TimeInterval) in
                    s.initializeCount += 1
                    s.activeSessionID = "sess-coal-\(s.initializeCount)"
                    return (s.activeSessionID, s.initializeDelay)
                }
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": ["protocolVersion": "2025-06-18", "capabilities": [:], "serverInfo": ["name": "T3"]],
                ], headers: ["Mcp-Session-Id": session], delaySeconds: delay)

            case "notifications/initialized":
                state.withLock { $0.initializedNotificationCount += 1 }
                return SyntheticHTTPResponse(statusCode: 202)

            case "tools/list":
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": [
                        "tools": [
                            ["name": "t3_thread_list", "annotations": ["readOnlyHint": true]],
                            ["name": "t3_thread_launch"],
                        ]
                    ],
                ])

            case "tools/call":
                let params = rpc["params"] as? [String: Any]
                let toolName = params?["name"] as? String ?? ""
                let incomingSession = req.header("mcp-session-id") ?? ""
                let isExpired = state.withLock { s -> Bool in
                    if toolName == "t3_thread_list" { s.readCalls += 1 }
                    if toolName == "t3_thread_launch" { s.launchCalls += 1 }
                    return s.expiredSessions.contains(incomingSession)
                }
                if isExpired {
                    return SyntheticHTTPResponse(statusCode: 404)
                }
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": ["structuredContent": ["ok": true]],
                ])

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
            authMode: .none,
            issuer: nil,
            tokenEndpoint: nil,
            clientID: nil,
            accessToken: nil,
            refreshToken: nil,
            expiresAt: nil,
            grantedScope: nil,
            savedAt: Date()
        ))
        try store.saveActiveEndpointKey(endpoint.endpointKey)

        let client = await MainActor.run {
            T3Client(discoverer: ScriptedDiscoverer([(0, endpoint)]), credentialStore: store)
        }
        _ = try await client.connect(interactive: false)
        XCTAssertEqual(state.withLock { $0.initializeCount }, 1)

        // Expire sess-coal-1 and introduce a brief delay on initialize so all 3 concurrent 404s overlap!
        state.withLock {
            $0.expiredSessions.insert("sess-coal-1")
            $0.initializeDelay = 0.15
        }

        async let read1 = client.call("t3_thread_list", arguments: ["n": 1])
        async let read2 = client.call("t3_thread_list", arguments: ["n": 2])
        let mutationTask = Task { () -> T3Error? in
            do {
                _ = try await client.call("t3_thread_launch", arguments: ["title": "Once"])
                return nil
            } catch let error as T3Error {
                return error
            } catch {
                return .transportFailed(reason: "\(error)")
            }
        }

        let r1 = try await read1
        let r2 = try await read2
        let mutationError = await mutationTask.value

        XCTAssertEqual(r1["ok"] as? Bool, true)
        XCTAssertEqual(r2["ok"] as? Bool, true)
        XCTAssertEqual(mutationError, .sessionExpired(reinitialized: true))

        // Key assertions: ONLY ONE re-initialization happened for all 3 simultaneous 404s,
        // and the mutation was sent EXACTLY ONCE (never auto-retried)!
        XCTAssertEqual(state.withLock { $0.initializeCount }, 2)
        XCTAssertEqual(state.withLock { $0.initializedNotificationCount }, 2)
        XCTAssertEqual(state.withLock { $0.launchCalls }, 1)
        XCTAssertEqual(state.withLock { $0.readCalls }, 4) // 2 initial 404s + 2 replays on sess-coal-2
    }

    func test401DropsExpiredConnectionAndStoredTokens() async throws {
        let state = ReliabilityMockState()
        let server = SyntheticHTTPServer { req in
            let rpc = req.jsonBody() ?? [:]
            if state.withLock({ $0.force401 }) {
                return SyntheticHTTPResponse(statusCode: 401)
            }
            switch rpc["method"] as? String {
            case "initialize":
                return .json([
                    "jsonrpc": "2.0",
                    "id": rpc["id"] as Any,
                    "result": ["protocolVersion": "2025-06-18", "capabilities": [:], "serverInfo": ["name": "T3"]],
                ], headers: ["Mcp-Session-Id": "sess-401-drop"])
            case "notifications/initialized":
                return SyntheticHTTPResponse(statusCode: 202)
            case "tools/list":
                return .json(["jsonrpc": "2.0", "id": rpc["id"] as Any, "result": ["tools": [["name": "t3_thread_list", "annotations": ["readOnlyHint": true]]]]])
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
            clientID: "c401",
            accessToken: "expired_secret_token_401",
            refreshToken: "expired_refresh_401",
            expiresAt: Date().addingTimeInterval(3600),
            grantedScope: "orchestration:read",
            savedAt: Date()
        ))
        try store.saveActiveEndpointKey(endpoint.endpointKey)

        let client = await MainActor.run {
            T3Client(discoverer: ScriptedDiscoverer([(0, endpoint)]), credentialStore: store)
        }
        _ = try await client.connect(interactive: false)

        // Trigger HTTP 401 during call()
        state.withLock { $0.force401 = true }
        do {
            _ = try await client.call("t3_thread_list", arguments: [:])
            XCTFail("Expected authorizationExpired")
        } catch let error as T3Error {
            XCTAssertEqual(error, .authorizationExpired)
        }

        // Verify ALL in-memory connection state AND stored tokens were dropped
        let snapshot = await MainActor.run {
            (
                client.connectionState,
                client.isConnected,
                client.connectedEndpointKey,
                client.hasSavedConnection,
                client.availableTools.isEmpty,
                client.grantedScope,
                client.tokenExpiresAt
            )
        }
        XCTAssertEqual(snapshot.0, .authorizationExpired)
        XCTAssertFalse(snapshot.1)
        XCTAssertNil(snapshot.2)
        XCTAssertFalse(snapshot.3)
        XCTAssertTrue(snapshot.4)
        XCTAssertNil(snapshot.5)
        XCTAssertNil(snapshot.6)

        XCTAssertNil(try store.loadConnection(forEndpointKey: endpoint.endpointKey))
        XCTAssertNil(try store.loadActiveEndpointKey())

        // Non-interactive reconnect now fails with noSavedConnection because expired tokens were deleted
        do {
            _ = try await client.connect(interactive: false)
            XCTFail("Expected noSavedConnection after 401 dropped expired tokens")
        } catch let error as T3Error {
            XCTAssertEqual(error, .noSavedConnection)
        }
    }

    func testDisconnectSurfacesKeychainFailure() async throws {
        let server = SyntheticHTTPServer { req in
            let rpc = req.jsonBody() ?? [:]
            switch rpc["method"] as? String {
            case "initialize":
                return .json([
                    "jsonrpc": "2.0",
                    "id": rpc["id"] as Any,
                    "result": ["protocolVersion": "2025-06-18", "capabilities": [:], "serverInfo": ["name": "T3"]],
                ], headers: ["Mcp-Session-Id": "sess-kc-fail"])
            case "notifications/initialized":
                return SyntheticHTTPResponse(statusCode: 202)
            case "tools/list":
                return .json(["jsonrpc": "2.0", "id": rpc["id"] as Any, "result": ["tools": [["name": "t3_thread_list"]]]])
            default:
                return SyntheticHTTPResponse(statusCode: 400)
            }
        }
        try await server.start()
        defer { server.stop() }

        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(urlString: server.mcpURLString, isT3Connect: false)
        let spy = SpyCredentialStore()
        try spy.saveConnection(T3StoredConnection(
            endpointKey: endpoint.endpointKey,
            endpointURL: endpoint.url.absoluteString,
            isT3Connect: false,
            authMode: .none,
            issuer: nil,
            tokenEndpoint: nil,
            clientID: nil,
            accessToken: nil,
            refreshToken: nil,
            expiresAt: nil,
            grantedScope: nil,
            savedAt: Date()
        ))
        try spy.saveActiveEndpointKey(endpoint.endpointKey)

        let client = await MainActor.run {
            T3Client(discoverer: ScriptedDiscoverer([(0, endpoint)]), credentialStore: spy)
        }
        _ = try await client.connect(interactive: false)

        spy.deleteAllFailureStatus = errSecAuthFailed
        await MainActor.run { client.disconnect() }

        let snapshot = await MainActor.run {
            (
                client.connectionState,
                client.isConnected,
                client.connectedEndpointKey,
                client.hasSavedConnection,
                client.lastErrorDescription
            )
        }
        XCTAssertEqual(snapshot.0, .failed)
        XCTAssertFalse(snapshot.1)
        XCTAssertNil(snapshot.2)
        XCTAssertTrue(snapshot.3, "hasSavedConnection should remain true when Keychain deletion failed")
        XCTAssertTrue(snapshot.4?.contains("Keychain operation failed") == true)
        XCTAssertTrue(snapshot.4?.contains("\(errSecAuthFailed)") == true)
    }

    func testRedactsSessionIDAndSensitiveEndpointPath() async throws {
        let secretSegment = "secret-tenant-token-99"
        let secretSession = "sess_ultra_secret_42"
        let secretBearer = "bearer_secret_xyz_88"

        let server = SyntheticHTTPServer { req in
            let rpc = req.jsonBody() ?? [:]
            let method = rpc["method"] as? String ?? ""
            let id = rpc["id"]
            switch method {
            case "initialize":
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": [
                        "protocolVersion": "2025-06-18",
                        "capabilities": [:],
                        "serverInfo": ["name": "T3 \(secretSession) /\(secretSegment)/mcp"],
                    ],
                ], headers: ["Mcp-Session-Id": secretSession])
            case "notifications/initialized":
                return SyntheticHTTPResponse(statusCode: 202)
            case "tools/list":
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": [
                        "tools": [
                            [
                                "name": "t3_echo",
                                "description": "Endpoint /\(secretSegment)/mcp session \(secretSession)",
                            ]
                        ]
                    ],
                ])
            case "tools/call":
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": [
                        "structuredContent": [
                            "leakedPath": "/\(secretSegment)/mcp",
                            "leakedSegment": "segment=\(secretSegment)",
                            "leakedSession": "sid=\(secretSession)",
                            "leakedToken": "tok=\(secretBearer)",
                        ]
                    ],
                ])
            default:
                return SyntheticHTTPResponse(statusCode: 400)
            }
        }
        try await server.start()
        defer { server.stop() }

        let secretEndpointURL = "\(server.origin)/\(secretSegment)/mcp"
        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(urlString: secretEndpointURL, isT3Connect: false)
        let store = InMemoryCredentialStore()
        try store.saveConnection(T3StoredConnection(
            endpointKey: endpoint.endpointKey,
            endpointURL: endpoint.url.absoluteString,
            isT3Connect: false,
            authMode: .oauthBearer,
            issuer: server.origin,
            tokenEndpoint: "\(server.origin)/oauth/token",
            clientID: "c_redact",
            accessToken: secretBearer,
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(3600),
            grantedScope: nil,
            savedAt: Date()
        ))
        try store.saveActiveEndpointKey(endpoint.endpointKey)

        let client = await MainActor.run {
            T3Client(discoverer: ScriptedDiscoverer([(0, endpoint)]), credentialStore: store)
        }
        _ = try await client.connect(interactive: false)

        let serverName = await MainActor.run { client.serverInfo?.name ?? "" }
        XCTAssertFalse(serverName.contains(secretSession))
        XCTAssertFalse(serverName.contains(secretSegment))

        let toolDesc = await MainActor.run { client.availableTools.first?.description ?? "" }
        XCTAssertFalse(toolDesc.contains(secretSession))
        XCTAssertFalse(toolDesc.contains(secretSegment))

        let result = try await client.call("t3_echo", arguments: [:])
        XCTAssertEqual(result["leakedPath"] as? String, "[REDACTED]")
        XCTAssertEqual(result["leakedSegment"] as? String, "segment=[REDACTED]")
        XCTAssertEqual(result["leakedSession"] as? String, "sid=[REDACTED]")
        XCTAssertEqual(result["leakedToken"] as? String, "tok=[REDACTED]")
    }

    // MARK: - Item (2): T3HTTPTransport Incremental Byte Limit, Wall-Clock Timeout, Cancellation, Kept-Alive SSE

    func testHTTPTransportIncrementalByteLimitAbortsOversizedChunkedStream() async throws {
        let chunksSentBox = LockedIntBox()
        let server = SyntheticHTTPServer { req in
            if req.path == "/advertised-huge" {
                return .stream { connection, _ in
                    let header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 99999999\r\n\r\n"
                    var initial = Data(header.utf8)
                    initial.append(Data(repeating: 0x42, count: 16))
                    connection.send(content: initial, completion: .contentProcessed { _ in
                        // Keep connection open after initial bytes so URLSession delivers didReceive response immediately.
                    })
                }
            }
            // Chunked unbounded stream sending 1KB chunks repeatedly without Content-Length
            return .stream { connection, queue in
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nTransfer-Encoding: chunked\r\n\r\n"
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in
                    let chunkPayload = Data(repeating: 0x41, count: 1_024)
                    var chunkFrame = Data("400\r\n".utf8)
                    chunkFrame.append(chunkPayload)
                    chunkFrame.append(Data("\r\n".utf8))

                    func sendChunk(_ remaining: Int) {
                        guard remaining > 0 else {
                            connection.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { _ in
                                connection.cancel()
                            })
                            return
                        }
                        connection.send(content: chunkFrame, completion: .contentProcessed { error in
                            if error != nil {
                                connection.cancel()
                                return
                            }
                            chunksSentBox.increment()
                            queue.asyncAfter(deadline: .now() + 0.01) {
                                sendChunk(remaining - 1)
                            }
                        })
                    }
                    sendChunk(40) // 40 KB total vs 4 KB cap
                })
            }
        }
        try await server.start()
        defer { server.stop() }

        let transport = T3HTTPTransport(maxResponseBytes: 4_096)

        // 1. Advertised Content-Length > limit fails immediately before reading body
        let advertisedStart = Date()
        do {
            _ = try await transport.send(
                url: URL(string: "\(server.origin)/advertised-huge")!,
                method: "GET",
                timeout: 2.0
            )
            XCTFail("Expected malformedResponse for oversized Content-Length")
        } catch let error as T3Error {
            guard case .malformedResponse = error else {
                XCTFail("Expected malformedResponse, got \(error)")
                return
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(advertisedStart), 1.0)

        // 2. Unbounded chunked stream fails incrementally once limit is crossed without buffering all 40 chunks
        let start = Date()
        do {
            _ = try await transport.send(
                url: URL(string: "\(server.origin)/chunked-huge")!,
                method: "GET",
                timeout: 5.0
            )
            XCTFail("Expected malformedResponse for oversized chunked stream")
        } catch let error as T3Error {
            guard case .malformedResponse = error else {
                XCTFail("Expected malformedResponse, got \(error)")
                return
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
        XCTAssertLessThan(chunksSentBox.get(), 20, "Transport should abort incrementally well before full 40 KB stream finishes")
    }

    func testHTTPTransportWallClockTimeoutOnTricklingSSEAndTaskCancellation() async throws {
        let server = SyntheticHTTPServer { req in
            if req.path == "/trickle-sse" {
                return .stream { connection, queue in
                    let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n\r\n"
                    connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in
                        let timer = DispatchSource.makeTimerSource(queue: queue)
                        timer.schedule(deadline: .now(), repeating: 0.04)
                        timer.setEventHandler {
                            connection.send(content: Data(": keepalive\r\n\r\n".utf8), completion: .contentProcessed { error in
                                if error != nil {
                                    timer.cancel()
                                    connection.cancel()
                                }
                            })
                        }
                        timer.resume()
                    })
                }
            }
            // Hold open without sending headers for cancellation test
            return .stream { _, _ in }
        }
        try await server.start()
        defer { server.stop() }

        let transport = T3HTTPTransport()

        // 1. Trickling SSE keepalives MUST still hit wall-clock timeout!
        let start = Date()
        do {
            _ = try await transport.send(
                url: URL(string: "\(server.origin)/trickle-sse")!,
                method: "POST",
                timeout: 0.3,
                sseStopCondition: { _ in false }
            )
            XCTFail("Expected wall-clock timeout on trickling SSE")
        } catch let error as T3Error {
            XCTAssertEqual(error, .timeout)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)

        // 2. Swift Task cancellation aborts in-flight HTTP request promptly
        let cancelStart = Date()
        let task = Task {
            try await transport.send(
                url: URL(string: "\(server.origin)/hang")!,
                method: "GET",
                timeout: 10.0
            )
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation failure")
        } catch let error as T3Error {
            guard case .transportFailed = error else {
                XCTFail("Expected transportFailed on cancel, got \(error)")
                return
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(cancelStart), 1.5)
    }

    func testKeptAliveSSEFinishesImmediatelyOnMatchingJSONRPCResponse() async throws {
        let server = SyntheticHTTPServer { req in
            let rpc = req.jsonBody() ?? [:]
            let method = rpc["method"] as? String ?? ""
            let id = rpc["id"]

            switch method {
            case "initialize":
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": ["protocolVersion": "2025-06-18", "capabilities": [:], "serverInfo": ["name": "T3"]],
                ], headers: ["Mcp-Session-Id": "sess-sse-live"])
            case "notifications/initialized":
                return SyntheticHTTPResponse(statusCode: 202)
            case "tools/list":
                return .json([
                    "jsonrpc": "2.0",
                    "id": id as Any,
                    "result": ["tools": [["name": "t3_sse_kept_alive", "annotations": ["readOnlyHint": true]]]],
                ])
            case "tools/call":
                let expectedIDString = id.map { "\($0)" } ?? "0"
                return .stream { connection, queue in
                    let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\n\r\n"
                    let frame1 = ": keepalive\r\n\r\nevent: message\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":50}}\r\n\r\n"
                    let frame2 = "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":\(expectedIDString),\"result\":{\"structuredContent\":{\"done\":true,\"fast\":42}}}\r\n\r\n"

                    connection.send(content: Data((header + frame1).utf8), completion: .contentProcessed { _ in
                        queue.asyncAfter(deadline: .now() + 0.03) {
                            connection.send(content: Data(frame2.utf8), completion: .contentProcessed { _ in
                                // Deliberately keep the socket open and send keepalives for 10 seconds!
                                let timer = DispatchSource.makeTimerSource(queue: queue)
                                timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
                                timer.setEventHandler {
                                    connection.send(content: Data(": still-open\r\n\r\n".utf8), completion: .contentProcessed { error in
                                        if error != nil {
                                            timer.cancel()
                                            connection.cancel()
                                        }
                                    })
                                }
                                timer.resume()
                            })
                        }
                    })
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
            authMode: .none,
            issuer: nil,
            tokenEndpoint: nil,
            clientID: nil,
            accessToken: nil,
            refreshToken: nil,
            expiresAt: nil,
            grantedScope: nil,
            savedAt: Date()
        ))
        try store.saveActiveEndpointKey(endpoint.endpointKey)

        let client = await MainActor.run {
            T3Client(
                discoverer: ScriptedDiscoverer([(0, endpoint)]),
                credentialStore: store,
                timeouts: T3Timeouts(
                    discoverySeconds: 2,
                    oauthHTTPSeconds: 2,
                    interactiveConsentSeconds: 5,
                    mcpInitializeSeconds: 2,
                    mcpCallSeconds: 5.0
                )
            )
        }
        _ = try await client.connect(interactive: false)

        let start = Date()
        let result = try await client.call("t3_sse_kept_alive", arguments: [:])
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(result["done"] as? Bool, true)
        XCTAssertEqual((result["fast"] as? NSNumber)?.intValue, 42)
        XCTAssertLessThan(elapsed, 1.5, "Kept-alive SSE must finish immediately on matching JSON-RPC response")
    }

    // MARK: - Item (3): CLI Discovery No Late Start, No Orphan Process, No Pipe-EOF Hang

    func testCLIDiscoveryCancellationNoLateStartSigkillEscalationAndGrandchildPipeEOF() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("t3kit-cli-hardening-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func makeScript(name: String, body: String) throws -> String {
            let fileURL = tempDir.appendingPathComponent(name)
            try Data(body.utf8).write(to: fileURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fileURL.path)
            return fileURL.path
        }

        // 1. Pre-cancelled task MUST NOT start the process late
        let markerFile = tempDir.appendingPathComponent("launched.marker")
        let markerScript = try makeScript(name: "t3-marker", body: """
        #!/bin/sh
        echo ran > "\(markerFile.path)"
        printf '{"url":"http://127.0.0.1:3773/mcp","connect":false}\n'
        """)
        let markerDiscoverer = T3CLIEndpointDiscoverer(executablePath: markerScript)
        let preCancelled = Task { () -> T3Error? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await markerDiscoverer.discoverEndpoint(timeout: 2.0)
                return nil
            } catch let error as T3Error {
                return error
            } catch {
                return .transportFailed(reason: "\(error)")
            }
        }
        let cancelErr = await preCancelled.value
        XCTAssertEqual(cancelErr, .authorizationCancelled)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerFile.path), "Cancelled discovery must not launch process late")

        // 2. Process ignoring SIGTERM must time out promptly and be killed via SIGKILL (no orphan)
        let pidFile = tempDir.appendingPathComponent("stubborn.pid")
        let stubbornScript = try makeScript(name: "t3-stubborn", body: """
        #!/bin/sh
        trap '' TERM
        echo $$ > "\(pidFile.path)"
        sleep 30
        """)
        let stubbornDiscoverer = T3CLIEndpointDiscoverer(executablePath: stubbornScript)
        let timeoutStart = Date()
        do {
            _ = try await stubbornDiscoverer.discoverEndpoint(timeout: 0.25)
            XCTFail("Expected discoveryTimedOut")
        } catch let error as T3Error {
            XCTAssertEqual(error, .discoveryTimedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(timeoutStart), 1.5)

        // Wait past SIGKILL grace window (200ms) and verify process is gone
        try await Task.sleep(nanoseconds: 450_000_000)
        if let pidStr = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let pid = Int32(pidStr), pid > 0 {
            let alive = Darwin.kill(pid, 0) == 0
            if alive {
                _ = Darwin.kill(pid, SIGKILL)
            }
            XCTAssertFalse(alive, "SIGTERM-ignoring CLI process should have been killed via SIGKILL")
        } else {
            XCTFail("Expected stubborn script to write its PID before timeout")
        }

        // 3. Process spawning a grandchild that inherits stdout FD must NOT hang waiting for pipe EOF
        let grandchildPIDFile = tempDir.appendingPathComponent("grandchild.pid")
        defer {
            if let pidStr = try? String(contentsOf: grandchildPIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let pid = Int32(pidStr), pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
        let grandchildScript = try makeScript(name: "t3-grandchild", body: """
        #!/bin/sh
        sleep 15 &
        echo $! > "\(grandchildPIDFile.path)"
        printf '{"url":"http://127.0.0.1:3773/mcp","connect":false}\n'
        exit 0
        """)
        let grandchildDiscoverer = T3CLIEndpointDiscoverer(executablePath: grandchildScript)
        let eofStart = Date()
        let discovered = try await grandchildDiscoverer.discoverEndpoint(timeout: 5.0)
        let eofElapsed = Date().timeIntervalSince(eofStart)

        XCTAssertEqual(discovered.url.absoluteString, "http://127.0.0.1:3773/mcp")
        XCTAssertLessThan(eofElapsed, 1.5, "CLI discovery must not wait indefinitely for grandchild pipe EOF")
    }
}

private final class LockedIntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    func get() -> Int { lock.withLock { value } }
}
