import CryptoKit
import Foundation
import XCTest
@testable import T3Kit

private struct StaticDiscoverer: T3EndpointDiscovering {
    let endpoint: T3Endpoint
    func discoverEndpoint(timeout: TimeInterval) async throws -> T3Endpoint {
        endpoint
    }
}

private final class MutableDiscoverer: T3EndpointDiscovering, @unchecked Sendable {
    private let lock = NSLock()
    private var current: T3Endpoint

    init(_ endpoint: T3Endpoint) {
        self.current = endpoint
    }

    func set(_ endpoint: T3Endpoint) {
        lock.lock()
        current = endpoint
        lock.unlock()
    }

    func discoverEndpoint(timeout: TimeInterval) async throws -> T3Endpoint {
        lock.withLock { current }
    }
}

/// Drives the REAL `T3LoopbackCallbackServer` over real loopback TCP HTTP without launching a desktop browser.
private final class LoopbackTestBroker: OAuthAuthorizationBroker, @unchecked Sendable {
    private let inner: SystemBrowserAuthorizationBroker
    private let lock = NSLock()
    private(set) var openedURLs: [URL] = []

    init(
        sendFaviconFirst: Bool = false,
        tamperState: String? = nil,
        tamperIssuer: String? = nil,
        callbackError: String? = nil,
        onAuthorizeURL: (@Sendable (URL) -> (code: String, issuer: String?))? = nil
    ) {
        let captureLock = NSLock()
        let urlBox = URLBox()

        self.inner = SystemBrowserAuthorizationBroker { authURL in
            captureLock.withLock {
                urlBox.urls.append(authURL)
            }

            Task.detached {
                guard let comps = URLComponents(url: authURL, resolvingAgainstBaseURL: true),
                      let redirectStr = comps.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                      let redirectBase = URLComponents(string: redirectStr)
                else {
                    return
                }

                let state = comps.queryItems?.first(where: { $0.name == "state" })?.value ?? ""

                // Optional incidental browser request to /favicon.ico to verify listener ignores it cleanly
                if sendFaviconFirst, let port = redirectBase.port,
                   let faviconURL = URL(string: "http://127.0.0.1:\(port)/favicon.ico") {
                    _ = try? await URLSession.shared.data(from: faviconURL)
                }

                var callbackComps = redirectBase
                if let callbackError {
                    callbackComps.queryItems = [
                        URLQueryItem(name: "error", value: callbackError),
                        URLQueryItem(name: "error_description", value: "User declined consent"),
                        URLQueryItem(name: "state", value: tamperState ?? state),
                    ]
                } else {
                    let result = onAuthorizeURL?(authURL) ?? (code: "auth_code_default", issuer: nil)
                    var items = [
                        URLQueryItem(name: "code", value: result.code),
                        URLQueryItem(name: "state", value: tamperState ?? state),
                    ]
                    if let iss = tamperIssuer ?? result.issuer {
                        items.append(URLQueryItem(name: "iss", value: iss))
                    }
                    callbackComps.queryItems = items
                }

                if let callbackURL = callbackComps.url {
                    _ = try? await URLSession.shared.data(from: callbackURL)
                }
            }
            return true
        }
        self.urlBox = urlBox
    }

    private let urlBox: URLBox

    private final class URLBox: @unchecked Sendable {
        var urls: [URL] = []
    }

    var openedAuthorizationURLs: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urlBox.urls
    }

    func prepareRedirectURI() async throws -> URL {
        try await inner.prepareRedirectURI()
    }

    func authorize(authorizationURL: URL, timeout: TimeInterval) async throws -> OAuthCallbackResult {
        try await inner.authorize(authorizationURL: authorizationURL, timeout: timeout)
    }

    func cancel() {
        inner.cancel()
    }
}

/// Broker that fails the test if interactive authorization is ever attempted during non-interactive reconnect.
private final class ForbiddenInteractiveBroker: OAuthAuthorizationBroker, @unchecked Sendable {
    private let lock = NSLock()
    private var attempted = false

    var wasAttempted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return attempted
    }

    func prepareRedirectURI() async throws -> URL {
        lock.withLock { attempted = true }
        throw T3Error.authorizationRequired
    }

    func authorize(authorizationURL: URL, timeout: TimeInterval) async throws -> OAuthCallbackResult {
        lock.withLock { attempted = true }
        throw T3Error.authorizationRequired
    }

    func cancel() {}
}

final class T3OAuthFlowTests: XCTestCase {
    func testFullOAuthPKCEDCRAndRealLoopbackCallbackEndToEnd() async throws {
        let serverState = OAuthMockState()
        let server = SyntheticHTTPServer { _ in SyntheticHTTPResponse(statusCode: 500) }
        try await server.start()
        defer { server.stop() }

        let origin = server.origin
        let mcpURL = server.mcpURLString

        server.setHandler { req in
            switch (req.method, req.path) {
            case ("GET", "/.well-known/oauth-protected-resource/mcp"):
                return .json([
                    "resource": mcpURL,
                    "authorization_servers": [origin + "/"], // Trailing slash tested explicitly!
                    "scopes_supported": ["orchestration:read", "orchestration:operate"],
                    "bearer_methods_supported": ["header"],
                    "resource_name": "T3 Code",
                ])

            case ("GET", "/.well-known/oauth-authorization-server"):
                return .json([
                    "issuer": origin,
                    "authorization_endpoint": "\(origin)/oauth/mcp/authorize",
                    "token_endpoint": "\(origin)/oauth/mcp/token",
                    "registration_endpoint": "\(origin)/oauth/mcp/register",
                    "response_types_supported": ["code"],
                    "grant_types_supported": ["authorization_code"], // Matches T3 Code McpOAuth.ts
                    "code_challenge_methods_supported": ["S256"],
                    "token_endpoint_auth_methods_supported": ["none"],
                ])

            case ("POST", "/oauth/mcp/register"):
                guard let body = req.jsonBody(),
                      let redirectURIs = body["redirect_uris"] as? [String],
                      let firstRedirect = redirectURIs.first,
                      let grantTypes = body["grant_types"] as? [String],
                      grantTypes == ["authorization_code"], // Must adapt to grant_types_supported!
                      (body["token_endpoint_auth_method"] as? String) == "none"
                else {
                    return SyntheticHTTPResponse(statusCode: 400)
                }
                serverState.registeredRedirectURI = firstRedirect
                return .json([
                    "client_id": "dcr_client_42",
                    "redirect_uris": redirectURIs,
                ], statusCode: 201)

            case ("POST", "/oauth/mcp/token"):
                let form = req.formBody()
                guard form["grant_type"] == "authorization_code",
                      form["client_id"] == "dcr_client_42",
                      form["code"] == serverState.issuedCode,
                      form["redirect_uri"] == serverState.registeredRedirectURI,
                      form["resource"] == mcpURL,
                      let verifier = form["code_verifier"],
                      T3OAuthClient.pkceS256Challenge(for: verifier) == serverState.expectedCodeChallenge
                else {
                    return SyntheticHTTPResponse(statusCode: 400)
                }
                return .json([
                    "access_token": "synthetic_access_token_xyz",
                    "token_type": "Bearer",
                    "expires_in": 3600,
                    "scope": "orchestration:read orchestration:operate",
                ])

            case ("POST", "/mcp"):
                guard req.header("authorization") == "Bearer synthetic_access_token_xyz" else {
                    return SyntheticHTTPResponse(
                        statusCode: 401,
                        headers: [
                            "WWW-Authenticate": "Bearer resource_metadata=\"\(origin)/.well-known/oauth-protected-resource/mcp\", scope=\"orchestration:read orchestration:operate\""
                        ]
                    )
                }
                guard let rpc = req.jsonBody(), let method = rpc["method"] as? String else {
                    return SyntheticHTTPResponse(statusCode: 400)
                }
                let id = rpc["id"]
                switch method {
                case "initialize":
                    return .json([
                        "jsonrpc": "2.0",
                        "id": id as Any,
                        "result": [
                            "protocolVersion": "2025-06-18",
                            "capabilities": ["tools": [:]],
                            "serverInfo": ["name": "Synthetic T3", "version": "0.1.0"],
                        ],
                    ], headers: ["Mcp-Session-Id": "sess_oauth_1"])
                case "notifications/initialized":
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
                default:
                    return SyntheticHTTPResponse(statusCode: 400)
                }

            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }

        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(urlString: mcpURL, isT3Connect: false)
        let store = InMemoryCredentialStore()
        let broker = LoopbackTestBroker(sendFaviconFirst: true) { authURL in
            let comps = URLComponents(url: authURL, resolvingAgainstBaseURL: true)
            let challenge = comps?.queryItems?.first(where: { $0.name == "code_challenge" })?.value ?? ""
            serverState.expectedCodeChallenge = challenge
            serverState.issuedCode = "code_pkce_verified"
            return (code: "code_pkce_verified", issuer: origin)
        }

        let client = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: store,
                authorizationBroker: broker
            )
        }

        let label = try await client.discover()
        XCTAssertEqual(label, "Local (127.0.0.1:\(server.port))")
        XCTAssertFalse(label.contains("/mcp"))

        let tools = try await client.connect(interactive: true)
        XCTAssertEqual(tools, ["t3_thread_list", "t3_thread_launch"])

        let state = await MainActor.run { (client.connectionState, client.grantedScope, client.hasSavedConnection, client.connectedLabel) }
        XCTAssertEqual(state.0, .connected)
        XCTAssertEqual(state.1, "orchestration:read orchestration:operate")
        XCTAssertTrue(state.2)
        XCTAssertEqual(state.3, label)

        // Verify the ephemeral loopback listener is closed immediately after consent!
        if let redirectURI = serverState.registeredRedirectURI, let url = URL(string: redirectURI) {
            do {
                _ = try await URLSession.shared.data(from: url)
                XCTFail("Expected ephemeral loopback listener to be closed after consent completed")
            } catch {
                // Connection refused is expected
            }
        }

        // Now verify non-interactive reconnect succeeds with saved scoped credentials and NEVER opens browser
        let forbiddenBroker = ForbiddenInteractiveBroker()
        let reconnectedClient = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: store,
                authorizationBroker: forbiddenBroker
            )
        }
        let reconnectedTools = try await reconnectedClient.connect(interactive: false)
        XCTAssertEqual(reconnectedTools, ["t3_thread_list", "t3_thread_launch"])
        XCTAssertFalse(forbiddenBroker.wasAttempted)

        // Explicit disconnect wipes stored credentials so non-interactive reconnect fails
        await MainActor.run { reconnectedClient.disconnect() }
        let afterDisconnect = await MainActor.run { (reconnectedClient.connectionState, reconnectedClient.hasSavedConnection, reconnectedClient.availableToolNames) }
        XCTAssertEqual(afterDisconnect.0, .disconnected)
        XCTAssertFalse(afterDisconnect.1)
        XCTAssertTrue(afterDisconnect.2.isEmpty)

        do {
            _ = try await reconnectedClient.connect(interactive: false)
            XCTFail("Expected connect(interactive: false) to fail after disconnect()")
        } catch let error as T3Error {
            XCTAssertEqual(error, .noSavedConnection)
        }
    }

    func testNonInteractiveRefreshAndExpiryBoundaries() async throws {
        let server = SyntheticHTTPServer { _ in SyntheticHTTPResponse(statusCode: 500) }
        try await server.start()
        defer { server.stop() }

        let origin = server.origin
        let mcpURL = server.mcpURLString
        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(urlString: mcpURL, isT3Connect: false)

        server.setHandler { req in
            switch (req.method, req.path) {
            case ("POST", "/oauth/mcp/token"):
                let form = req.formBody()
                guard form["grant_type"] == "refresh_token",
                      form["refresh_token"] == "refresh_valid_1",
                      form["client_id"] == "client_1"
                else {
                    return SyntheticHTTPResponse(statusCode: 400)
                }
                return .json([
                    "access_token": "fresh_access_token_2",
                    "token_type": "Bearer",
                    "expires_in": 3600,
                    "refresh_token": "refresh_valid_2",
                ])
            case ("POST", "/mcp"):
                guard req.header("authorization") == "Bearer fresh_access_token_2" else {
                    return SyntheticHTTPResponse(statusCode: 401)
                }
                let rpc = req.jsonBody() ?? [:]
                let method = rpc["method"] as? String ?? ""
                if method == "initialize" {
                    return .json([
                        "jsonrpc": "2.0",
                        "id": rpc["id"] as Any,
                        "result": ["protocolVersion": "2025-06-18", "capabilities": [:], "serverInfo": ["name": "T3"]],
                    ])
                } else if method == "notifications/initialized" {
                    return SyntheticHTTPResponse(statusCode: 202)
                } else {
                    return .json(["jsonrpc": "2.0", "id": rpc["id"] as Any, "result": ["tools": [["name": "t3_thread_list"]]]])
                }
            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }

        let store = InMemoryCredentialStore()
        try store.saveConnection(T3StoredConnection(
            endpointKey: endpoint.endpointKey,
            endpointURL: mcpURL,
            isT3Connect: false,
            authMode: .oauthBearer,
            issuer: origin,
            tokenEndpoint: "\(origin)/oauth/mcp/token",
            clientID: "client_1",
            accessToken: "expired_access_token",
            refreshToken: "refresh_valid_1",
            expiresAt: Date().addingTimeInterval(-60),
            grantedScope: "orchestration:read",
            savedAt: Date()
        ))
        try store.saveActiveEndpointKey(endpoint.endpointKey)

        let forbiddenBroker = ForbiddenInteractiveBroker()
        let client = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: store,
                authorizationBroker: forbiddenBroker
            )
        }

        let tools = try await client.connect(interactive: false)
        XCTAssertEqual(tools, ["t3_thread_list"])
        XCTAssertFalse(forbiddenBroker.wasAttempted)
        let storedAfter = try store.loadConnection(forEndpointKey: endpoint.endpointKey)
        XCTAssertEqual(storedAfter?.accessToken, "fresh_access_token_2")
        XCTAssertEqual(storedAfter?.refreshToken, "refresh_valid_2")

        // Now test expired token WITHOUT refresh_token fails non-interactively without opening browser
        try store.saveConnection(T3StoredConnection(
            endpointKey: endpoint.endpointKey,
            endpointURL: mcpURL,
            isT3Connect: false,
            authMode: .oauthBearer,
            issuer: origin,
            tokenEndpoint: "\(origin)/oauth/mcp/token",
            clientID: "client_1",
            accessToken: "expired_no_refresh",
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(-60),
            grantedScope: "orchestration:read",
            savedAt: Date()
        ))
        let client2 = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: store,
                authorizationBroker: forbiddenBroker
            )
        }
        do {
            _ = try await client2.connect(interactive: false)
            XCTFail("Expected authorizationExpired")
        } catch let error as T3Error {
            XCTAssertEqual(error, .authorizationExpired)
        }
        XCTAssertFalse(forbiddenBroker.wasAttempted)
    }

    func testNeverSilentlyFollowsChangedEndpointOrReusesScopedCredentials() async throws {
        let serverA = SyntheticHTTPServer { _ in SyntheticHTTPResponse(statusCode: 500) }
        let serverB = SyntheticHTTPServer { _ in SyntheticHTTPResponse(statusCode: 500) }
        try await serverA.start()
        try await serverB.start()
        defer {
            serverA.stop()
            serverB.stop()
        }

        serverB.setHandler { req in
            // Endpoint B must NEVER receive Endpoint A's token!
            XCTAssertNotEqual(req.header("authorization"), "Bearer token_scoped_to_A")
            return SyntheticHTTPResponse(statusCode: 401)
        }

        let endpointA = try T3EndpointPolicy.validateMCPEndpoint(urlString: serverA.mcpURLString, isT3Connect: false)
        let endpointB = try T3EndpointPolicy.validateMCPEndpoint(urlString: serverB.mcpURLString, isT3Connect: false)

        let store = InMemoryCredentialStore()
        try store.saveConnection(T3StoredConnection(
            endpointKey: endpointA.endpointKey,
            endpointURL: endpointA.url.absoluteString,
            isT3Connect: false,
            authMode: .oauthBearer,
            issuer: serverA.origin,
            tokenEndpoint: "\(serverA.origin)/oauth/mcp/token",
            clientID: "client_A",
            accessToken: "token_scoped_to_A",
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(3600),
            grantedScope: "orchestration:read",
            savedAt: Date()
        ))
        try store.saveActiveEndpointKey(endpointA.endpointKey)

        let discoverer = MutableDiscoverer(endpointB)
        let forbiddenBroker = ForbiddenInteractiveBroker()
        let client = await MainActor.run {
            T3Client(
                discoverer: discoverer,
                credentialStore: store,
                authorizationBroker: forbiddenBroker
            )
        }

        // Discover reports changed endpoint B
        let discoveredLabel = try await client.discover()
        XCTAssertEqual(discoveredLabel, endpointB.displayLabel)
        let hasChange = await MainActor.run { client.hasUnconfirmedEndpointChange }
        XCTAssertTrue(hasChange)

        // Non-interactive reconnect MUST refuse to silently switch to Endpoint B
        do {
            _ = try await client.connect(interactive: false)
            XCTFail("Expected endpointChanged error")
        } catch let error as T3Error {
            XCTAssertEqual(error, .endpointChanged(savedLabel: endpointA.displayLabel, discoveredLabel: endpointB.displayLabel))
        }
        XCTAssertTrue(serverB.recordedRequests().isEmpty)

        // Even when interactive connect targets Endpoint B, Endpoint A's token is NEVER sent to Endpoint B
        do {
            _ = try await client.connect(interactive: true)
            XCTFail("Expected metadata discovery failure on stub server B")
        } catch {
            // Expected because serverB returns 401 and 404 on metadata; assertion inside serverB verified no token leak!
        }
    }

    func testRejectsArbitraryHostRedirectsAndOAuthSecurityViolations() async throws {
        let server = SyntheticHTTPServer { _ in SyntheticHTTPResponse(statusCode: 500) }
        try await server.start()
        defer { server.stop() }

        let origin = server.origin
        let mcpURL = server.mcpURLString
        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(urlString: mcpURL, isT3Connect: false)

        // Case 1: MCP endpoint returns 302 redirect to another host -> MUST NOT follow!
        server.setHandler { _ in
            .redirect(to: "https://evil.example.com/steal-token", statusCode: 302)
        }
        let client1 = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: InMemoryCredentialStore(),
                authorizationBroker: ForbiddenInteractiveBroker()
            )
        }
        do {
            _ = try await client1.connect(interactive: true)
            XCTFail("Expected unexpectedRedirect")
        } catch let error as T3Error {
            XCTAssertEqual(error, .unexpectedRedirect(statusCode: 302))
        }

        // Case 2: 401 WWW-Authenticate points resource_metadata to a different origin -> MUST reject!
        server.setHandler { _ in
            SyntheticHTTPResponse(
                statusCode: 401,
                headers: ["WWW-Authenticate": "Bearer resource_metadata=\"https://evil.example.com/.well-known/oauth-protected-resource\""]
            )
        }
        do {
            _ = try await client1.connect(interactive: true)
            XCTFail("Expected oauthSecurityViolation")
        } catch let error as T3Error {
            guard case .oauthSecurityViolation = error else {
                XCTFail("Expected oauthSecurityViolation, got \(error)")
                return
            }
        }

        // Case 3: AS metadata issuer mismatch -> MUST reject!
        server.setHandler { req in
            switch req.path {
            case "/mcp":
                return SyntheticHTTPResponse(statusCode: 401)
            case "/.well-known/oauth-protected-resource/mcp":
                return .json(["resource": mcpURL, "authorization_servers": [origin]])
            case "/.well-known/oauth-authorization-server":
                return .json([
                    "issuer": "https://other.example.com",
                    "authorization_endpoint": "\(origin)/oauth/authorize",
                    "token_endpoint": "\(origin)/oauth/token",
                    "registration_endpoint": "\(origin)/oauth/register",
                ])
            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }
        do {
            _ = try await client1.connect(interactive: true)
            XCTFail("Expected oauthSecurityViolation for issuer mismatch")
        } catch let error as T3Error {
            guard case .oauthSecurityViolation = error else {
                XCTFail("Expected oauthSecurityViolation, got \(error)")
                return
            }
        }

        // Case 4: Callback state mismatch -> MUST reject!
        server.setHandler { req in
            switch req.path {
            case "/mcp":
                return SyntheticHTTPResponse(statusCode: 401)
            case "/.well-known/oauth-protected-resource/mcp":
                return .json(["resource": mcpURL, "authorization_servers": [origin]])
            case "/.well-known/oauth-authorization-server":
                return .json([
                    "issuer": origin,
                    "authorization_endpoint": "\(origin)/oauth/authorize",
                    "token_endpoint": "\(origin)/oauth/token",
                    "registration_endpoint": "\(origin)/oauth/register",
                    "code_challenge_methods_supported": ["S256"],
                ])
            case "/oauth/register":
                return .json(["client_id": "c1"], statusCode: 201)
            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }

        let tamperedStateBroker = LoopbackTestBroker(tamperState: "forged_state_value")
        let client2 = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: InMemoryCredentialStore(),
                authorizationBroker: tamperedStateBroker
            )
        }
        do {
            _ = try await client2.connect(interactive: true)
            XCTFail("Expected oauthStateMismatch")
        } catch let error as T3Error {
            XCTAssertEqual(error, .oauthStateMismatch)
        }

        // Case 5: Callback iss mismatch (RFC 9207) -> MUST reject!
        let tamperedIssBroker = LoopbackTestBroker(tamperIssuer: "https://attacker.example.com")
        let client3 = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: InMemoryCredentialStore(),
                authorizationBroker: tamperedIssBroker
            )
        }
        do {
            _ = try await client3.connect(interactive: true)
            XCTFail("Expected oauthIssuerMismatch")
        } catch let error as T3Error {
            XCTAssertEqual(error, .oauthIssuerMismatch)
        }

        // Case 6: Callback access_denied -> MUST map cleanly to authorizationDenied
        let deniedBroker = LoopbackTestBroker(callbackError: "access_denied")
        let client4 = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: InMemoryCredentialStore(),
                authorizationBroker: deniedBroker
            )
        }
        do {
            _ = try await client4.connect(interactive: true)
            XCTFail("Expected authorizationDenied")
        } catch let error as T3Error {
            guard case .authorizationDenied = error else {
                XCTFail("Expected authorizationDenied, got \(error)")
                return
            }
        }

        // Case 7: PKCE without S256 advertised -> MUST reject!
        server.setHandler { req in
            switch req.path {
            case "/mcp":
                return SyntheticHTTPResponse(statusCode: 401)
            case "/.well-known/oauth-protected-resource/mcp":
                return .json(["resource": mcpURL, "authorization_servers": [origin]])
            case "/.well-known/oauth-authorization-server":
                return .json([
                    "issuer": origin,
                    "authorization_endpoint": "\(origin)/oauth/authorize",
                    "token_endpoint": "\(origin)/oauth/token",
                    "registration_endpoint": "\(origin)/oauth/register",
                    "code_challenge_methods_supported": ["plain"],
                ])
            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }
        do {
            _ = try await client1.connect(interactive: true)
            XCTFail("Expected oauthSecurityViolation when S256 is unsupported")
        } catch let error as T3Error {
            guard case .oauthSecurityViolation = error else {
                XCTFail("Expected oauthSecurityViolation, got \(error)")
                return
            }
        }

        // Case 8: Redirect on token endpoint -> MUST NOT follow!
        server.setHandler { req in
            switch req.path {
            case "/mcp":
                return SyntheticHTTPResponse(statusCode: 401)
            case "/.well-known/oauth-protected-resource/mcp":
                return .json(["resource": mcpURL, "authorization_servers": [origin]])
            case "/.well-known/oauth-authorization-server":
                return .json([
                    "issuer": origin,
                    "authorization_endpoint": "\(origin)/oauth/authorize",
                    "token_endpoint": "\(origin)/oauth/token",
                    "registration_endpoint": "\(origin)/oauth/register",
                    "code_challenge_methods_supported": ["S256"],
                ])
            case "/oauth/register":
                return .json(["client_id": "c_redir"], statusCode: 201)
            case "/oauth/token":
                return .redirect(to: "https://evil.example.com/capture-code", statusCode: 307)
            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }
        let normalBroker = LoopbackTestBroker()
        let client5 = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: InMemoryCredentialStore(),
                authorizationBroker: normalBroker
            )
        }
        do {
            _ = try await client5.connect(interactive: true)
            XCTFail("Expected unexpectedRedirect on token endpoint")
        } catch let error as T3Error {
            XCTAssertEqual(error, .unexpectedRedirect(statusCode: 307))
        }
    }

    func testDisconnectCancelsInFlightInteractiveConsentAndClosesLoopbackListener() async throws {
        let server = SyntheticHTTPServer { _ in SyntheticHTTPResponse(statusCode: 500) }
        try await server.start()
        defer { server.stop() }

        let origin = server.origin
        let mcpURL = server.mcpURLString
        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(urlString: mcpURL, isT3Connect: false)

        server.setHandler { req in
            switch req.path {
            case "/mcp":
                return SyntheticHTTPResponse(statusCode: 401)
            case "/.well-known/oauth-protected-resource/mcp":
                return .json(["resource": mcpURL, "authorization_servers": [origin]])
            case "/.well-known/oauth-authorization-server":
                return .json([
                    "issuer": origin,
                    "authorization_endpoint": "\(origin)/oauth/authorize",
                    "token_endpoint": "\(origin)/oauth/token",
                    "registration_endpoint": "\(origin)/oauth/register",
                    "code_challenge_methods_supported": ["S256"],
                ])
            case "/oauth/register":
                return .json(["client_id": "c_cancel"], statusCode: 201)
            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }

        let capturedRedirect = LockedStringBox()
        let openedSignal = AsyncSignal()
        let hangingBroker = SystemBrowserAuthorizationBroker { authURL in
            if let comps = URLComponents(url: authURL, resolvingAgainstBaseURL: true),
               let redirect = comps.queryItems?.first(where: { $0.name == "redirect_uri" })?.value {
                capturedRedirect.set(redirect)
            }
            openedSignal.signal()
            return true
        }

        let client = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: InMemoryCredentialStore(),
                authorizationBroker: hangingBroker,
                timeouts: T3Timeouts(
                    discoverySeconds: 2,
                    oauthHTTPSeconds: 2,
                    interactiveConsentSeconds: 10,
                    mcpInitializeSeconds: 2,
                    mcpCallSeconds: 2
                )
            )
        }

        let connectTask = Task {
            try await client.connect(interactive: true)
        }

        await openedSignal.wait()
        await MainActor.run { client.disconnect() }

        do {
            _ = try await connectTask.value
            XCTFail("Expected authorizationCancelled after disconnect()")
        } catch let error as T3Error {
            XCTAssertEqual(error, .authorizationCancelled)
        }

        // Confirm ephemeral loopback listener is closed immediately after disconnect
        if let redirectStr = capturedRedirect.get(), let url = URL(string: redirectStr) {
            do {
                _ = try await URLSession.shared.data(from: url)
                XCTFail("Expected loopback listener to be closed after disconnect()")
            } catch {
                // Connection refused expected
            }
        }
    }

    func testOAuthHardeningAdvertisedIssMissingS256OffOriginResourceFallbackAndDuplicateCallback() async throws {
        let server = SyntheticHTTPServer { _ in SyntheticHTTPResponse(statusCode: 500) }
        try await server.start()
        defer { server.stop() }

        let origin = server.origin
        let mcpURL = server.mcpURLString
        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(urlString: mcpURL, isT3Connect: false)

        // 1. AS advertises authorization_response_iss_parameter_supported=true, callback omits iss -> MUST reject!
        server.setHandler { req in
            switch req.path {
            case "/mcp":
                return SyntheticHTTPResponse(statusCode: 401)
            case "/.well-known/oauth-protected-resource/mcp":
                return .json(["resource": mcpURL, "authorization_servers": [origin]])
            case "/.well-known/oauth-authorization-server":
                return .json([
                    "issuer": origin,
                    "authorization_endpoint": "\(origin)/oauth/authorize",
                    "token_endpoint": "\(origin)/oauth/token",
                    "registration_endpoint": "\(origin)/oauth/register",
                    "code_challenge_methods_supported": ["S256"],
                    "authorization_response_iss_parameter_supported": true,
                ])
            case "/oauth/register":
                return .json(["client_id": "c_iss"], statusCode: 201)
            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }

        let noIssBroker = LoopbackTestBroker { _ in (code: "code_no_iss", issuer: nil) }
        let clientIss = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: InMemoryCredentialStore(),
                authorizationBroker: noIssBroker
            )
        }
        do {
            _ = try await clientIss.connect(interactive: true)
            XCTFail("Expected oauthIssuerMismatch when advertised iss parameter is omitted")
        } catch let error as T3Error {
            XCTAssertEqual(error, .oauthIssuerMismatch)
        }

        // 2. AS omits code_challenge_methods_supported completely -> MUST reject!
        server.setHandler { req in
            switch req.path {
            case "/mcp":
                return SyntheticHTTPResponse(statusCode: 401)
            case "/.well-known/oauth-protected-resource/mcp":
                return .json(["resource": mcpURL, "authorization_servers": [origin]])
            case "/.well-known/oauth-authorization-server":
                return .json([
                    "issuer": origin,
                    "authorization_endpoint": "\(origin)/oauth/authorize",
                    "token_endpoint": "\(origin)/oauth/token",
                    "registration_endpoint": "\(origin)/oauth/register",
                ])
            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }
        let clientNoS256 = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: InMemoryCredentialStore(),
                authorizationBroker: ForbiddenInteractiveBroker()
            )
        }
        do {
            _ = try await clientNoS256.connect(interactive: true)
            XCTFail("Expected oauthSecurityViolation when code_challenge_methods_supported is omitted")
        } catch let error as T3Error {
            guard case .oauthSecurityViolation = error else {
                XCTFail("Expected oauthSecurityViolation, got \(error)")
                return
            }
        }

        // 3. Off-origin authorization_servers entry in PRM -> MUST reject!
        server.setHandler { req in
            switch req.path {
            case "/mcp":
                return SyntheticHTTPResponse(statusCode: 401)
            case "/.well-known/oauth-protected-resource/mcp":
                return .json(["resource": mcpURL, "authorization_servers": ["https://evil.example.com"]])
            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }
        do {
            _ = try await clientNoS256.connect(interactive: true)
            XCTFail("Expected oauthSecurityViolation for off-origin authorization server")
        } catch let error as T3Error {
            guard case .oauthSecurityViolation = error else {
                XCTFail("Expected oauthSecurityViolation, got \(error)")
                return
            }
        }

        // 4. PRM resource pointing to unrelated sibling path on same origin -> MUST reject!
        server.setHandler { req in
            switch req.path {
            case "/mcp":
                return SyntheticHTTPResponse(statusCode: 401)
            case "/.well-known/oauth-protected-resource/mcp":
                return .json(["resource": "\(origin)/unrelated", "authorization_servers": [origin]])
            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }
        do {
            _ = try await clientNoS256.connect(interactive: true)
            XCTFail("Expected oauthSecurityViolation for mismatched PRM resource path")
        } catch let error as T3Error {
            guard case .oauthSecurityViolation = error else {
                XCTFail("Expected oauthSecurityViolation, got \(error)")
                return
            }
        }

        // 5. Real loopback callback receiving duplicate `code` query parameters -> HTTP 400 and oauthSecurityViolation!
        server.setHandler { req in
            switch req.path {
            case "/mcp":
                return SyntheticHTTPResponse(statusCode: 401)
            case "/.well-known/oauth-protected-resource/mcp":
                return .json(["resource": mcpURL, "authorization_servers": [origin]])
            case "/.well-known/oauth-authorization-server":
                return .json([
                    "issuer": origin,
                    "authorization_endpoint": "\(origin)/oauth/authorize",
                    "token_endpoint": "\(origin)/oauth/token",
                    "registration_endpoint": "\(origin)/oauth/register",
                    "code_challenge_methods_supported": ["S256"],
                ])
            case "/oauth/register":
                return .json(["client_id": "c_dup"], statusCode: 201)
            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }
        let dupCallbackBroker = SystemBrowserAuthorizationBroker { authURL in
            Task.detached {
                guard let comps = URLComponents(url: authURL, resolvingAgainstBaseURL: true),
                      let redirectStr = comps.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                      let state = comps.queryItems?.first(where: { $0.name == "state" })?.value,
                      let dupURL = URL(string: "\(redirectStr)?code=first&code=second&state=\(state)")
                else {
                    return
                }
                _ = try? await URLSession.shared.data(from: dupURL)
            }
            return true
        }
        let clientDup = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: InMemoryCredentialStore(),
                authorizationBroker: dupCallbackBroker
            )
        }
        do {
            _ = try await clientDup.connect(interactive: true)
            XCTFail("Expected oauthSecurityViolation on duplicate callback parameters")
        } catch let error as T3Error {
            guard case .oauthSecurityViolation = error else {
                XCTFail("Expected oauthSecurityViolation, got \(error)")
                return
            }
        }

        // 6. PRM root well-known fallback with origin-level resource URI persists resourceURI across refresh!
        let stateBox = OAuthMockState()
        let refreshResourceBox = LockedStringBox()
        server.setHandler { req in
            switch (req.method, req.path) {
            case ("GET", "/.well-known/oauth-protected-resource/mcp"):
                // Force fallback to root well-known!
                return SyntheticHTTPResponse(statusCode: 404)
            case ("GET", "/.well-known/oauth-protected-resource"):
                return .json([
                    "resource": origin, // Origin-level resource covers /mcp
                    "authorization_servers": [origin],
                ])
            case ("GET", "/.well-known/oauth-authorization-server"):
                return .json([
                    "issuer": origin,
                    "authorization_endpoint": "\(origin)/oauth/authorize",
                    "token_endpoint": "\(origin)/oauth/token",
                    "registration_endpoint": "\(origin)/oauth/register",
                    "code_challenge_methods_supported": ["S256"],
                    "grant_types_supported": ["authorization_code", "refresh_token"],
                    "authorization_response_iss_parameter_supported": true,
                ])
            case ("POST", "/oauth/register"):
                return .json(["client_id": "c_origin_res"], statusCode: 201)
            case ("POST", "/oauth/token"):
                let form = req.formBody()
                if form["grant_type"] == "authorization_code" {
                    XCTAssertEqual(form["resource"], origin)
                    return .json([
                        "access_token": "tok_initial_origin_res",
                        "refresh_token": "ref_origin_res_1",
                        "token_type": "Bearer",
                        "expires_in": 1,
                    ])
                } else if form["grant_type"] == "refresh_token" {
                    if let res = form["resource"] {
                        refreshResourceBox.set(res)
                    }
                    return .json([
                        "access_token": "tok_refreshed_origin_res",
                        "refresh_token": "ref_origin_res_2",
                        "token_type": "Bearer",
                        "expires_in": 3600,
                    ])
                }
                return SyntheticHTTPResponse(statusCode: 400)
            case ("POST", "/mcp"):
                guard req.header("authorization") == "Bearer tok_initial_origin_res"
                    || req.header("authorization") == "Bearer tok_refreshed_origin_res"
                else {
                    return SyntheticHTTPResponse(statusCode: 401)
                }
                let rpc = req.jsonBody() ?? [:]
                let method = rpc["method"] as? String ?? ""
                if method == "initialize" {
                    return .json([
                        "jsonrpc": "2.0",
                        "id": rpc["id"] as Any,
                        "result": ["protocolVersion": "2025-06-18", "capabilities": [:], "serverInfo": ["name": "T3"]],
                    ])
                } else if method == "notifications/initialized" {
                    return SyntheticHTTPResponse(statusCode: 202)
                } else {
                    return .json(["jsonrpc": "2.0", "id": rpc["id"] as Any, "result": ["tools": [["name": "t3_thread_list"]]]])
                }
            default:
                return SyntheticHTTPResponse(statusCode: 404)
            }
        }

        let store = InMemoryCredentialStore()
        let okBroker = LoopbackTestBroker { authURL in
            let comps = URLComponents(url: authURL, resolvingAgainstBaseURL: true)
            XCTAssertEqual(comps?.queryItems?.first(where: { $0.name == "resource" })?.value, origin)
            stateBox.issuedCode = "code_origin_res"
            return (code: "code_origin_res", issuer: origin)
        }
        let clientFallback = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: store,
                authorizationBroker: okBroker
            )
        }
        _ = try await clientFallback.connect(interactive: true)
        let savedRecord = try store.loadConnection(forEndpointKey: endpoint.endpointKey)
        XCTAssertEqual(savedRecord?.resourceURI, origin)

        // Force non-interactive refresh (expires_in was 1s, inside 30s leeway -> triggers refresh)
        let clientRefresh = await MainActor.run {
            T3Client(
                discoverer: StaticDiscoverer(endpoint: endpoint),
                credentialStore: store,
                authorizationBroker: ForbiddenInteractiveBroker()
            )
        }
        _ = try await clientRefresh.connect(interactive: false)
        XCTAssertEqual(refreshResourceBox.get(), origin)
    }
}

private final class LockedStringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ v: String) { lock.withLock { value = v } }
    func get() -> String? { lock.withLock { value } }
}

private final class AsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            signaled = true
            let list = waiters
            waiters.removeAll()
            return list
        }
        for w in toResume { w.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let immediate = lock.withLock { () -> Bool in
                if signaled { return true }
                waiters.append(continuation)
                return false
            }
            if immediate {
                continuation.resume()
            }
        }
    }
}

private final class OAuthMockState: @unchecked Sendable {
    private let lock = NSLock()
    private var _registeredRedirectURI: String?
    private var _expectedCodeChallenge: String?
    private var _issuedCode: String?

    var registeredRedirectURI: String? {
        get { lock.lock(); defer { lock.unlock() }; return _registeredRedirectURI }
        set { lock.lock(); _registeredRedirectURI = newValue; lock.unlock() }
    }
    var expectedCodeChallenge: String? {
        get { lock.lock(); defer { lock.unlock() }; return _expectedCodeChallenge }
        set { lock.lock(); _expectedCodeChallenge = newValue; lock.unlock() }
    }
    var issuedCode: String? {
        get { lock.lock(); defer { lock.unlock() }; return _issuedCode }
        set { lock.lock(); _issuedCode = newValue; lock.unlock() }
    }
}
