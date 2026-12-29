import CryptoKit
import Foundation
import Security

#if canImport(AppKit)
import AppKit
#endif

/// Abstraction over opening the interactive OAuth consent URL and capturing its loopback callback.
internal protocol OAuthAuthorizationBroker: Sendable {
    /// Starts a temporary callback receiver, returning the bound redirect URI (must be loopback `http://127.0.0.1:<port>/...`).
    func prepareRedirectURI() async throws -> URL

    /// Presents `authorizationURL` to the user and awaits the callback result until `timeout`.
    func authorize(authorizationURL: URL, timeout: TimeInterval) async throws -> OAuthCallbackResult

    /// Cancels any active consent wait and tears down any temporary callback listener immediately.
    func cancel()
}

/// Production interactive broker: starts an ephemeral `127.0.0.1` loopback listener only for the duration of consent
/// and opens the user's default browser via `NSWorkspace` (preserving existing T3 Code / T3 Connect sessions).
internal final class SystemBrowserAuthorizationBroker: OAuthAuthorizationBroker, @unchecked Sendable {
    private let lock = NSLock()
    private var server: T3LoopbackCallbackServer?
    private let urlOpener: @Sendable (URL) async -> Bool

    init(urlOpener: (@Sendable (URL) async -> Bool)? = nil) {
        if let urlOpener {
            self.urlOpener = urlOpener
        } else {
            self.urlOpener = { url in
                #if canImport(AppKit)
                return await MainActor.run {
                    NSWorkspace.shared.open(url)
                }
                #else
                return false
                #endif
            }
        }
    }

    func prepareRedirectURI() async throws -> URL {
        let newServer = T3LoopbackCallbackServer()
        let previous = lock.withLock { () -> T3LoopbackCallbackServer? in
            let prev = server
            server = newServer
            return prev
        }
        previous?.stop()

        do {
            return try await newServer.start()
        } catch {
            newServer.stop()
            lock.withLock {
                if server === newServer {
                    server = nil
                }
            }
            throw error
        }
    }

    func authorize(authorizationURL: URL, timeout: TimeInterval) async throws -> OAuthCallbackResult {
        let activeServer: T3LoopbackCallbackServer = try lock.withLock {
            guard let server else {
                throw T3Error.authorizationCancelled
            }
            return server
        }

        defer {
            activeServer.stop()
            lock.withLock {
                if server === activeServer {
                    server = nil
                }
            }
        }

        let opened = await urlOpener(authorizationURL)
        guard opened else {
            throw T3Error.transportFailed(reason: "Unable to open system browser for OAuth authorization.")
        }

        return try await activeServer.waitForCallback(timeout: timeout)
    }

    func cancel() {
        lock.lock()
        let activeServer = server
        server = nil
        lock.unlock()
        activeServer?.stop()
    }
}

/// Parsed fields from an RFC 9728 `WWW-Authenticate: Bearer ...` challenge header.
internal struct WWWAuthenticateChallenge: Sendable, Equatable {
    let resourceMetadataURL: String?
    let scope: String?
    let error: String?
}

/// RFC 9728 OAuth 2.0 Protected Resource Metadata.
internal struct ProtectedResourceMetadata: Sendable, Equatable {
    let resource: String
    let authorizationServers: [String]
    let scopesSupported: [String]
    let bearerMethodsSupported: [String]?
    let resourceName: String?
}

/// RFC 8414 OAuth 2.0 Authorization Server Metadata.
internal struct AuthorizationServerMetadata: Sendable, Equatable {
    let issuer: String
    let authorizationEndpoint: URL
    let tokenEndpoint: URL
    let registrationEndpoint: URL?
    let codeChallengeMethodsSupported: [String]?
    let grantTypesSupported: [String]?
    let responseTypesSupported: [String]?
    let scopesSupported: [String]?
    let tokenEndpointAuthMethodsSupported: [String]?
    let authorizationResponseIssParameterSupported: Bool
}

/// Result of a completed OAuth 2.1 authorization code + PKCE exchange or refresh.
internal struct OAuthTokenResult: Sendable, Equatable {
    let issuer: String
    let tokenEndpoint: String
    let clientID: String
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Date?
    let grantedScope: String?
    let resourceURI: String
}

/// Production OAuth 2.1 PKCE (S256) + RFC 9728/8414 discovery + RFC 7591 DCR client.
internal final class T3OAuthClient: @unchecked Sendable {
    private let http: T3HTTPTransport
    private let broker: OAuthAuthorizationBroker
    private let clientName: String

    init(
        http: T3HTTPTransport,
        broker: OAuthAuthorizationBroker,
        clientName: String = "Sightline"
    ) {
        self.http = http
        self.broker = broker
        self.clientName = clientName
    }

    func cancelInteractiveAuthorization() {
        broker.cancel()
    }

    /// Executes full OAuth 2.1 discovery, dynamic client registration, PKCE S256 consent, and token exchange.
    func authorize(
        endpoint: T3Endpoint,
        wwwAuthenticateHeader: String?,
        timeouts: T3Timeouts
    ) async throws -> OAuthTokenResult {
        let challenge = wwwAuthenticateHeader.map(Self.parseWWWAuthenticate)

        // 1. Discover Protected Resource Metadata (RFC 9728)
        let prm = try await discoverProtectedResourceMetadata(
            endpoint: endpoint,
            challenge: challenge,
            timeout: timeouts.oauthHTTPSeconds
        )

        // 2. Validate authorization server URL strictly against MCP endpoint origin and transport security
        guard let rawAuthServer = prm.authorizationServers.first, !rawAuthServer.isEmpty else {
            throw T3Error.oauthMetadataInvalid(reason: "Protected resource metadata listed no authorization servers.")
        }
        let validatedAuthServerURL = try T3EndpointPolicy.validateOAuthURL(
            rawAuthServer,
            forMCPEndpoint: endpoint,
            requiredOrigin: endpoint.origin
        )
        guard let normalizedAuthServer = T3EndpointPolicy.normalizeIssuer(validatedAuthServerURL.absoluteString) else {
            throw T3Error.oauthMetadataInvalid(reason: "Authorization server URL could not be normalized.")
        }

        // 3. Discover Authorization Server Metadata (RFC 8414)
        let asMetadata = try await discoverAuthorizationServerMetadata(
            authServerURL: validatedAuthServerURL,
            expectedNormalizedIssuer: normalizedAuthServer,
            mcpEndpoint: endpoint,
            timeout: timeouts.oauthHTTPSeconds
        )

        // MCP Authorization / OAuth 2.1 requires explicit PKCE S256 support in AS metadata.
        guard let methods = asMetadata.codeChallengeMethodsSupported, methods.contains("S256") else {
            throw T3Error.oauthSecurityViolation(reason: "Authorization server does not advertise PKCE S256 support.")
        }
        if let responseTypes = asMetadata.responseTypesSupported, !responseTypes.contains("code") {
            throw T3Error.oauthMetadataInvalid(reason: "Authorization server does not support 'code' response type.")
        }
        if let grantTypes = asMetadata.grantTypesSupported, !grantTypes.contains("authorization_code") {
            throw T3Error.oauthMetadataInvalid(reason: "Authorization server does not support 'authorization_code' grant type.")
        }
        if let authMethods = asMetadata.tokenEndpointAuthMethodsSupported, !authMethods.contains("none") {
            throw T3Error.oauthMetadataInvalid(reason: "Authorization server does not support public client 'none' authentication.")
        }

        guard let registrationEndpoint = asMetadata.registrationEndpoint else {
            throw T3Error.oauthMetadataInvalid(reason: "Authorization server does not provide a dynamic client registration endpoint.")
        }

        // 4. Bind ephemeral loopback callback server strictly for the duration of DCR + consent
        let redirectURI = try await broker.prepareRedirectURI()
        defer {
            broker.cancel()
        }
        try T3EndpointPolicy.validateLoopbackRedirectURI(redirectURI)

        // 5. Dynamic Client Registration (RFC 7591)
        let clientID = try await registerPublicClient(
            registrationEndpoint: registrationEndpoint,
            redirectURI: redirectURI,
            asMetadata: asMetadata,
            timeout: timeouts.oauthHTTPSeconds
        )

        // 6. Generate PKCE S256 verifier/challenge + high-entropy state
        let codeVerifier = try Self.generateRandomBase64URL(byteCount: 32)
        let codeChallenge = Self.pkceS256Challenge(for: codeVerifier)
        let state = try Self.generateRandomBase64URL(byteCount: 32)

        // Select least-privilege/advertised scopes
        let requestedScope: String?
        if let challengeScope = challenge?.scope, !challengeScope.isEmpty {
            requestedScope = challengeScope
        } else if !prm.scopesSupported.isEmpty {
            requestedScope = prm.scopesSupported.joined(separator: " ")
        } else {
            requestedScope = nil
        }

        // 7. Build Authorization Request URL and verify origin/transport boundaries before opening browser
        let resourceURI = prm.resource
        let authURL = try buildAuthorizationURL(
            endpoint: asMetadata.authorizationEndpoint,
            clientID: clientID,
            redirectURI: redirectURI,
            codeChallenge: codeChallenge,
            state: state,
            resource: resourceURI,
            scope: requestedScope
        )
        _ = try T3EndpointPolicy.validateOAuthURL(
            authURL.absoluteString,
            forMCPEndpoint: endpoint,
            requiredOrigin: endpoint.origin,
            allowQuery: true
        )

        // 8. Interactive User Consent
        let callback = try await broker.authorize(
            authorizationURL: authURL,
            timeout: timeouts.interactiveConsentSeconds
        )

        // 9. Validate Callback (state, RFC 9207 iss, error, code)
        guard let returnedState = callback.state, Self.constantTimeEquals(returnedState, state) else {
            throw T3Error.oauthStateMismatch
        }

        if asMetadata.authorizationResponseIssParameterSupported {
            guard let returnedIssuer = callback.issuer,
                  !returnedIssuer.isEmpty,
                  let normalizedReturnedIssuer = T3EndpointPolicy.normalizeIssuer(returnedIssuer),
                  normalizedReturnedIssuer == normalizedAuthServer
            else {
                throw T3Error.oauthIssuerMismatch
            }
        } else if let returnedIssuer = callback.issuer {
            guard !returnedIssuer.isEmpty,
                  let normalizedReturnedIssuer = T3EndpointPolicy.normalizeIssuer(returnedIssuer),
                  normalizedReturnedIssuer == normalizedAuthServer
            else {
                throw T3Error.oauthIssuerMismatch
            }
        }

        if let errorCode = callback.error, !errorCode.isEmpty {
            let detail = callback.errorDescription.map { "\(errorCode): \($0)" } ?? errorCode
            throw T3Error.authorizationDenied(reason: detail)
        }

        guard let code = callback.code, !code.isEmpty else {
            throw T3Error.malformedResponse(reason: "OAuth callback did not include an authorization code.")
        }

        // 10. Exchange Authorization Code + PKCE Verifier for Token
        return try await exchangeAuthorizationCode(
            tokenEndpoint: asMetadata.tokenEndpoint,
            issuer: asMetadata.issuer,
            clientID: clientID,
            code: code,
            redirectURI: redirectURI,
            codeVerifier: codeVerifier,
            resource: resourceURI,
            timeout: timeouts.oauthHTTPSeconds
        )
    }

    /// Refreshes an expired access token non-interactively using a saved `refresh_token` against the pinned `token_endpoint`.
    func refreshAccessToken(
        endpoint: T3Endpoint,
        connection: T3StoredConnection,
        timeout: TimeInterval
    ) async throws -> OAuthTokenResult {
        guard let refreshToken = connection.refreshToken, !refreshToken.isEmpty,
              let tokenEndpointString = connection.tokenEndpoint,
              let clientID = connection.clientID, !clientID.isEmpty,
              let issuer = connection.issuer, !issuer.isEmpty
        else {
            throw T3Error.authorizationExpired
        }

        let validatedIssuerURL = try T3EndpointPolicy.validateOAuthURL(
            issuer,
            forMCPEndpoint: endpoint,
            requiredOrigin: endpoint.origin
        )
        guard let issuerOrigin = T3EndpointPolicy.canonicalOrigin(of: validatedIssuerURL) else {
            throw T3Error.oauthSecurityViolation(reason: "Saved issuer origin is invalid.")
        }
        let tokenEndpoint = try T3EndpointPolicy.validateOAuthURL(
            tokenEndpointString,
            forMCPEndpoint: endpoint,
            requiredOrigin: issuerOrigin
        )

        let resourceURI: String
        if let savedResource = connection.resourceURI, !savedResource.isEmpty {
            resourceURI = try T3EndpointPolicy.validateResourceURI(savedResource, forMCPEndpoint: endpoint)
        } else {
            resourceURI = endpoint.url.absoluteString
        }

        var form: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", clientID),
            ("resource", resourceURI),
        ]
        if let scope = connection.grantedScope, !scope.isEmpty {
            form.append(("scope", scope))
        }

        let response = try await http.send(
            url: tokenEndpoint,
            method: "POST",
            headers: [
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json",
            ],
            body: Self.formURLEncodedBody(form),
            timeout: timeout
        )

        guard (200..<300).contains(response.statusCode) else {
            throw T3Error.authorizationExpired
        }

        let parsed = try Self.parseTokenResponse(
            response.body,
            issuer: issuer,
            tokenEndpoint: tokenEndpoint.absoluteString,
            clientID: clientID,
            resourceURI: resourceURI,
            fallbackRefreshToken: refreshToken,
            fallbackScope: connection.grantedScope
        )
        return parsed
    }

    // MARK: - Discovery Helpers

    private func discoverProtectedResourceMetadata(
        endpoint: T3Endpoint,
        challenge: WWWAuthenticateChallenge?,
        timeout: TimeInterval
    ) async throws -> ProtectedResourceMetadata {
        var candidates: [URL] = []

        if let headerURL = challenge?.resourceMetadataURL {
            // Strict security boundary: resource_metadata from WWW-Authenticate MUST be same-origin as the MCP endpoint
            let validated = try T3EndpointPolicy.validateOAuthURL(
                headerURL,
                forMCPEndpoint: endpoint,
                requiredOrigin: endpoint.origin
            )
            candidates.append(validated)
        }

        // RFC 9728 well-known fallbacks (path-aware first, then root)
        if endpoint.path != "/" {
            let trimmedPath = endpoint.path.hasPrefix("/") ? endpoint.path : "/" + endpoint.path
            if let pathAware = URL(string: "\(endpoint.origin)/.well-known/oauth-protected-resource\(trimmedPath)") {
                candidates.append(pathAware)
            }
        }
        if let rootWellKnown = URL(string: "\(endpoint.origin)/.well-known/oauth-protected-resource") {
            candidates.append(rootWellKnown)
        }

        var lastError: Error = T3Error.oauthMetadataInvalid(reason: "Could not locate OAuth protected resource metadata.")
        for candidate in deduplicateURLs(candidates) {
            do {
                let response = try await http.send(
                    url: candidate,
                    method: "GET",
                    headers: ["Accept": "application/json"],
                    timeout: timeout
                )
                guard response.statusCode == 200 else {
                    lastError = T3Error.oauthMetadataInvalid(reason: "Protected resource metadata returned HTTP \(response.statusCode).")
                    continue
                }
                return try parseProtectedResourceMetadata(response.body, mcpEndpoint: endpoint)
            } catch let error as T3Error {
                // Immediately propagate security violations and redirects — never silently fall back past them
                switch error {
                case .unexpectedRedirect, .oauthSecurityViolation:
                    throw error
                default:
                    lastError = error
                }
            }
        }
        throw lastError
    }

    private func parseProtectedResourceMetadata(_ data: Data, mcpEndpoint: T3Endpoint) throws -> ProtectedResourceMetadata {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw T3Error.oauthMetadataInvalid(reason: "Protected resource metadata was not valid JSON.")
        }

        guard let rawResource = json["resource"] as? String else {
            throw T3Error.oauthMetadataInvalid(reason: "Protected resource metadata missing 'resource'.")
        }
        let resource = try T3EndpointPolicy.validateResourceURI(rawResource, forMCPEndpoint: mcpEndpoint)

        guard let authServers = json["authorization_servers"] as? [String], !authServers.isEmpty else {
            throw T3Error.oauthMetadataInvalid(reason: "Protected resource metadata missing 'authorization_servers'.")
        }

        let bearerMethods = json["bearer_methods_supported"] as? [String]
        if let bearerMethods, !bearerMethods.isEmpty, !bearerMethods.contains("header") {
            throw T3Error.oauthMetadataInvalid(reason: "Protected resource does not support Authorization header bearer tokens.")
        }

        let scopes = (json["scopes_supported"] as? [String]) ?? []
        let resourceName = json["resource_name"] as? String

        return ProtectedResourceMetadata(
            resource: resource,
            authorizationServers: authServers,
            scopesSupported: scopes,
            bearerMethodsSupported: bearerMethods,
            resourceName: resourceName
        )
    }

    private func discoverAuthorizationServerMetadata(
        authServerURL: URL,
        expectedNormalizedIssuer: String,
        mcpEndpoint: T3Endpoint,
        timeout: TimeInterval
    ) async throws -> AuthorizationServerMetadata {
        guard let origin = T3EndpointPolicy.canonicalOrigin(of: authServerURL) else {
            throw T3Error.oauthMetadataInvalid(reason: "Invalid authorization server origin.")
        }

        var path = URLComponents(url: authServerURL, resolvingAgainstBaseURL: true)?.path ?? ""
        while path.hasSuffix("/") {
            path.removeLast()
        }

        var candidates: [URL] = []
        if !path.isEmpty {
            let leadingPath = path.hasPrefix("/") ? path : "/" + path
            if let u1 = URL(string: "\(origin)/.well-known/oauth-authorization-server\(leadingPath)") {
                candidates.append(u1)
            }
            if let u2 = URL(string: "\(origin)/.well-known/openid-configuration\(leadingPath)") {
                candidates.append(u2)
            }
            if let u3 = URL(string: "\(origin)\(leadingPath)/.well-known/openid-configuration") {
                candidates.append(u3)
            }
        } else {
            if let u1 = URL(string: "\(origin)/.well-known/oauth-authorization-server") {
                candidates.append(u1)
            }
            if let u2 = URL(string: "\(origin)/.well-known/openid-configuration") {
                candidates.append(u2)
            }
        }

        var lastError: Error = T3Error.oauthMetadataInvalid(reason: "Could not locate OAuth authorization server metadata.")
        for candidate in deduplicateURLs(candidates) {
            do {
                let response = try await http.send(
                    url: candidate,
                    method: "GET",
                    headers: ["Accept": "application/json"],
                    timeout: timeout
                )
                guard response.statusCode == 200 else {
                    lastError = T3Error.oauthMetadataInvalid(reason: "Authorization server metadata returned HTTP \(response.statusCode).")
                    continue
                }
                return try parseAuthorizationServerMetadata(
                    response.body,
                    expectedNormalizedIssuer: expectedNormalizedIssuer,
                    trustedOrigin: origin,
                    mcpEndpoint: mcpEndpoint
                )
            } catch let error as T3Error {
                switch error {
                case .unexpectedRedirect, .oauthSecurityViolation:
                    throw error
                default:
                    lastError = error
                }
            }
        }
        throw lastError
    }

    private func parseAuthorizationServerMetadata(
        _ data: Data,
        expectedNormalizedIssuer: String,
        trustedOrigin: String,
        mcpEndpoint: T3Endpoint
    ) throws -> AuthorizationServerMetadata {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw T3Error.oauthMetadataInvalid(reason: "Authorization server metadata was not valid JSON.")
        }

        guard let issuer = json["issuer"] as? String,
              let normalizedIssuer = T3EndpointPolicy.normalizeIssuer(issuer)
        else {
            throw T3Error.oauthMetadataInvalid(reason: "Authorization server metadata missing valid 'issuer'.")
        }

        // RFC 8414 Section 3.3: issuer MUST identically match the queried authorization server identifier
        guard normalizedIssuer == expectedNormalizedIssuer else {
            throw T3Error.oauthSecurityViolation(reason: "Authorization server metadata 'issuer' does not match expected issuer.")
        }

        guard let authEndpointStr = json["authorization_endpoint"] as? String,
              let tokenEndpointStr = json["token_endpoint"] as? String
        else {
            throw T3Error.oauthMetadataInvalid(reason: "Authorization server metadata missing required endpoints.")
        }

        // Strict same-origin binding for all authorization server endpoints (no cross-host steering)
        let authorizationEndpoint = try T3EndpointPolicy.validateOAuthURL(
            authEndpointStr,
            forMCPEndpoint: mcpEndpoint,
            requiredOrigin: trustedOrigin
        )
        let tokenEndpoint = try T3EndpointPolicy.validateOAuthURL(
            tokenEndpointStr,
            forMCPEndpoint: mcpEndpoint,
            requiredOrigin: trustedOrigin
        )

        var registrationEndpoint: URL?
        if let regEndpointStr = json["registration_endpoint"] as? String, !regEndpointStr.isEmpty {
            registrationEndpoint = try T3EndpointPolicy.validateOAuthURL(
                regEndpointStr,
                forMCPEndpoint: mcpEndpoint,
                requiredOrigin: trustedOrigin
            )
        }

        return AuthorizationServerMetadata(
            issuer: normalizedIssuer,
            authorizationEndpoint: authorizationEndpoint,
            tokenEndpoint: tokenEndpoint,
            registrationEndpoint: registrationEndpoint,
            codeChallengeMethodsSupported: json["code_challenge_methods_supported"] as? [String],
            grantTypesSupported: json["grant_types_supported"] as? [String],
            responseTypesSupported: json["response_types_supported"] as? [String],
            scopesSupported: json["scopes_supported"] as? [String],
            tokenEndpointAuthMethodsSupported: json["token_endpoint_auth_methods_supported"] as? [String],
            authorizationResponseIssParameterSupported: (json["authorization_response_iss_parameter_supported"] as? Bool) ?? false
        )
    }

    // MARK: - Dynamic Client Registration (RFC 7591)

    private func registerPublicClient(
        registrationEndpoint: URL,
        redirectURI: URL,
        asMetadata: AuthorizationServerMetadata,
        timeout: TimeInterval
    ) async throws -> String {
        var grantTypes = ["authorization_code"]
        if let supported = asMetadata.grantTypesSupported {
            if supported.contains("refresh_token") {
                grantTypes.append("refresh_token")
            }
        } else {
            grantTypes.append("refresh_token")
        }

        let payload: [String: Any] = [
            "client_name": clientName,
            "redirect_uris": [redirectURI.absoluteString],
            "grant_types": grantTypes,
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ]

        let body = try JSONSerialization.data(withJSONObject: payload)
        let response = try await http.send(
            url: registrationEndpoint,
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Accept": "application/json",
            ],
            body: body,
            timeout: timeout
        )

        guard response.statusCode == 200 || response.statusCode == 201 else {
            throw T3Error.oauthRegistrationFailed(statusCode: response.statusCode)
        }

        guard let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              let clientID = json["client_id"] as? String, !clientID.isEmpty
        else {
            throw T3Error.oauthRegistrationFailed(statusCode: response.statusCode)
        }

        return clientID
    }

    // MARK: - Authorization URL & Token Exchange

    private func buildAuthorizationURL(
        endpoint: URL,
        clientID: String,
        redirectURI: URL,
        codeChallenge: String,
        state: String,
        resource: String,
        scope: String?
    ) throws -> URL {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: true) else {
            throw T3Error.oauthMetadataInvalid(reason: "Could not construct authorization URL.")
        }
        var items: [URLQueryItem] = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI.absoluteString),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "resource", value: resource),
        ]
        if let scope, !scope.isEmpty {
            items.append(URLQueryItem(name: "scope", value: scope))
        }
        components.queryItems = items
        guard let url = components.url else {
            throw T3Error.oauthMetadataInvalid(reason: "Failed to serialize authorization URL.")
        }
        return url
    }

    private func exchangeAuthorizationCode(
        tokenEndpoint: URL,
        issuer: String,
        clientID: String,
        code: String,
        redirectURI: URL,
        codeVerifier: String,
        resource: String,
        timeout: TimeInterval
    ) async throws -> OAuthTokenResult {
        let form: [(String, String)] = [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI.absoluteString),
            ("client_id", clientID),
            ("code_verifier", codeVerifier),
            ("resource", resource),
        ]

        let response = try await http.send(
            url: tokenEndpoint,
            method: "POST",
            headers: [
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json",
            ],
            body: Self.formURLEncodedBody(form),
            timeout: timeout
        )

        guard (200..<300).contains(response.statusCode) else {
            throw T3Error.oauthTokenExchangeFailed(statusCode: response.statusCode)
        }

        return try Self.parseTokenResponse(
            response.body,
            issuer: issuer,
            tokenEndpoint: tokenEndpoint.absoluteString,
            clientID: clientID,
            resourceURI: resource,
            fallbackRefreshToken: nil,
            fallbackScope: nil
        )
    }

    // MARK: - Static Parsing & Crypto Helpers

    internal static func parseTokenResponse(
        _ data: Data,
        issuer: String,
        tokenEndpoint: String,
        clientID: String,
        resourceURI: String,
        fallbackRefreshToken: String?,
        fallbackScope: String?
    ) throws -> OAuthTokenResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String, !accessToken.isEmpty
        else {
            throw T3Error.oauthTokenExchangeFailed(statusCode: nil)
        }

        let tokenType = (json["token_type"] as? String) ?? "Bearer"
        guard tokenType.lowercased() == "bearer" else {
            throw T3Error.oauthSecurityViolation(reason: "Unsupported OAuth token_type returned by server.")
        }

        var expiresAt: Date?
        if let expiresInNumber = json["expires_in"] as? NSNumber {
            let seconds = expiresInNumber.doubleValue
            if seconds > 0 {
                expiresAt = Date().addingTimeInterval(seconds)
            }
        }

        let refreshToken = (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackRefreshToken
        let grantedScope = (json["scope"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackScope

        return OAuthTokenResult(
            issuer: issuer,
            tokenEndpoint: tokenEndpoint,
            clientID: clientID,
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            grantedScope: grantedScope,
            resourceURI: resourceURI
        )
    }

    /// Parses `WWW-Authenticate: Bearer realm="...", resource_metadata="...", scope="..."`.
    internal static func parseWWWAuthenticate(_ header: String) -> WWWAuthenticateChallenge {
        var params: [String: String] = [:]
        let chars = Array(header)
        var i = 0

        func skipSeparators() {
            while i < chars.count && (chars[i] == " " || chars[i] == "\t" || chars[i] == ",") {
                i += 1
            }
        }

        // Skip leading scheme token if present (e.g., "Bearer ")
        skipSeparators()
        let start = i
        while i < chars.count && chars[i] != " " && chars[i] != "\t" && chars[i] != "=" && chars[i] != "," {
            i += 1
        }
        if i < chars.count && chars[i] == "=" {
            // Actually started with key=value directly
            i = start
        }

        while i < chars.count {
            skipSeparators()
            let keyStart = i
            while i < chars.count && chars[i] != "=" && chars[i] != " " && chars[i] != "," {
                i += 1
            }
            let key = String(chars[keyStart..<i]).lowercased()
            if i >= chars.count || chars[i] != "=" {
                // Skip non key=value token (such as a second auth scheme name)
                continue
            }
            i += 1 // consume '='
            guard i < chars.count else { break }

            let value: String
            if chars[i] == "\"" {
                i += 1 // consume opening quote
                var buf = ""
                while i < chars.count {
                    if chars[i] == "\\" && i + 1 < chars.count {
                        i += 1
                        buf.append(chars[i])
                        i += 1
                    } else if chars[i] == "\"" {
                        i += 1
                        break
                    } else {
                        buf.append(chars[i])
                        i += 1
                    }
                }
                value = buf
            } else {
                let valStart = i
                while i < chars.count && chars[i] != "," && chars[i] != " " && chars[i] != "\t" {
                    i += 1
                }
                value = String(chars[valStart..<i])
            }

            if !key.isEmpty && params[key] == nil {
                params[key] = value
            }
        }

        return WWWAuthenticateChallenge(
            resourceMetadataURL: params["resource_metadata"],
            scope: params["scope"],
            error: params["error"]
        )
    }

    internal static func generateRandomBase64URL(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        guard status == errSecSuccess else {
            throw T3Error.transportFailed(reason: "Secure random byte generation failed.")
        }
        return base64URLEncode(Data(bytes))
    }

    internal static func pkceS256Challenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URLEncode(Data(digest))
    }

    internal static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    internal static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for idx in 0..<a.count {
            diff |= a[idx] ^ b[idx]
        }
        return diff == 0
    }

    internal static func formURLEncodedBody(_ items: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = items.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }

    private func deduplicateURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.absoluteString).inserted }
    }
}
