import Combine
import Foundation

/// Main entry point for Sightline's T3 Code MCP connectivity.
/// Manages CLI endpoint discovery, endpoint-change protection, OAuth 2.1 PKCE with Keychain-scoped credentials,
/// Streamable HTTP MCP sessions, and safe non-retrying mutation dispatch.
@MainActor
public final class T3Client: ObservableObject {
    // MARK: - Read-only observable state

    @Published public private(set) var connectionState: T3ConnectionState = .disconnected
    @Published public private(set) var connectionKind: T3ConnectionKind?
    @Published public private(set) var discoveredLabel: String?
    @Published public private(set) var connectedLabel: String?
    @Published public private(set) var grantedScope: String?
    @Published public private(set) var serverInfo: T3ServerInfo?
    @Published public private(set) var availableTools: [T3ToolDescriptor] = []
    @Published public private(set) var tokenExpiresAt: Date?
    @Published public private(set) var hasSavedConnection: Bool = false
    @Published public private(set) var lastErrorDescription: String?

    public var isConnected: Bool {
        connectionState == .connected
    }

    public var availableToolNames: [String] {
        availableTools.map(\.name)
    }

    /// Canonical key for the currently connected MCP endpoint, used by callers to scope journal entries.
    public var connectedEndpointKey: String? {
        activeEndpoint?.endpointKey
    }

    /// True if a newly discovered endpoint differs from the currently saved endpoint and requires interactive confirmation.
    public var hasUnconfirmedEndpointChange: Bool {
        guard let pending = pendingDiscoveredEndpoint else {
            return false
        }
        guard let savedKey = cachedSavedEndpointKey ?? (try? credentialStore.loadActiveEndpointKey()) else {
            return false
        }
        return pending.endpointKey != savedKey
    }

    // MARK: - Internal dependencies & state

    private struct SessionReinitKey: Equatable {
        let generation: UInt64
        let staleSessionID: String
    }

    private enum SessionReinitOutcome: Sendable {
        case reinitialized
        case unauthorized
        case failed
        case cancelled
    }

    private let discoverer: T3EndpointDiscovering
    private let credentialStore: T3CredentialStore
    private let httpTransport: T3HTTPTransport
    private let oauthClient: T3OAuthClient
    private let mcpTransport: T3MCPTransport
    private let timeouts: T3Timeouts

    private var pendingDiscoveredEndpoint: T3Endpoint?
    private var activeEndpoint: T3Endpoint?
    private var activeConnection: T3StoredConnection?
    private var sessionID: String?
    private var negotiatedProtocolVersion: String?
    private var cachedSavedEndpointKey: String?
    private var connectionGeneration: UInt64 = 0
    private var discoveryGeneration: UInt64 = 0
    private var stateBeforeDiscovery: T3ConnectionState?
    private var inFlightSessionReinit: (key: SessionReinitKey, task: Task<SessionReinitOutcome, Never>)?

    // MARK: - Initializers

    public init() {
        let http = T3HTTPTransport()
        let broker = SystemBrowserAuthorizationBroker()
        self.discoverer = T3CLIEndpointDiscoverer()
        self.credentialStore = KeychainCredentialStore()
        self.httpTransport = http
        self.oauthClient = T3OAuthClient(http: http, broker: broker)
        self.mcpTransport = T3MCPTransport(http: http)
        self.timeouts = .default
    }

    internal init(
        discoverer: T3EndpointDiscovering,
        credentialStore: T3CredentialStore,
        httpTransport: T3HTTPTransport = T3HTTPTransport(),
        authorizationBroker: OAuthAuthorizationBroker = SystemBrowserAuthorizationBroker(),
        timeouts: T3Timeouts = .default
    ) {
        self.discoverer = discoverer
        self.credentialStore = credentialStore
        self.httpTransport = httpTransport
        self.oauthClient = T3OAuthClient(http: httpTransport, broker: authorizationBroker)
        self.mcpTransport = T3MCPTransport(http: httpTransport)
        self.timeouts = timeouts
    }

    // MARK: - Public API

    /// Discovers the running T3 Code MCP endpoint via `t3 mcp url --json` and returns a display-safe
    /// host/connection label for user confirmation before connecting. Never exposes raw URLs or credentials.
    public func discover() async throws -> String {
        discoveryGeneration &+= 1
        let discGen = discoveryGeneration
        let connGen = connectionGeneration

        if connectionState != .connected && connectionState != .discovering {
            stateBeforeDiscovery = connectionState
            connectionState = .discovering
        }
        lastErrorDescription = nil

        do {
            let endpoint = try await discoverer.discoverEndpoint(timeout: timeouts.discoverySeconds)
            guard discGen == discoveryGeneration && connGen == connectionGeneration else {
                throw T3Error.authorizationCancelled
            }
            pendingDiscoveredEndpoint = endpoint
            discoveredLabel = endpoint.displayLabel
            if connectionState == .discovering {
                connectionState = stateBeforeDiscovery ?? .disconnected
                stateBeforeDiscovery = nil
            }
            return endpoint.displayLabel
        } catch {
            let t3Error = mapError(error)
            if discGen == discoveryGeneration && connGen == connectionGeneration {
                lastErrorDescription = t3Error.localizedDescription
                if connectionState == .discovering {
                    connectionState = (t3Error == .authorizationCancelled)
                        ? (stateBeforeDiscovery ?? .disconnected)
                        : .failed
                    stateBeforeDiscovery = nil
                }
            }
            throw t3Error
        }
    }

    /// Connects to T3 Code MCP, negotiates protocol + tools, and returns the discovered tool names.
    /// - Parameter interactive: Pass `true` ONLY from an explicit user button press after confirming `discover()`.
    ///   Pass `false` to reconnect non-interactively to the previously saved endpoint with existing scoped credentials (or fail).
    public func connect(interactive: Bool) async throws -> [String] {
        // Invalidate any overlapping connect/discovery/reinit attempt immediately.
        connectionGeneration &+= 1
        discoveryGeneration &+= 1
        let generation = connectionGeneration

        oauthClient.cancelInteractiveAuthorization()
        inFlightSessionReinit?.task.cancel()
        inFlightSessionReinit = nil
        stateBeforeDiscovery = nil

        activeEndpoint = nil
        activeConnection = nil
        sessionID = nil
        negotiatedProtocolVersion = nil
        lastErrorDescription = nil

        var targetEndpointForCleanup: T3Endpoint?

        do {
            let targetEndpoint: T3Endpoint
            var existingRecord: T3StoredConnection?

            if interactive {
                if let pending = pendingDiscoveredEndpoint {
                    targetEndpoint = pending
                } else {
                    connectionState = .discovering
                    let discovered = try await discoverer.discoverEndpoint(timeout: timeouts.discoverySeconds)
                    try ensureSameGeneration(generation)
                    pendingDiscoveredEndpoint = discovered
                    discoveredLabel = discovered.displayLabel
                    targetEndpoint = discovered
                }
                existingRecord = try credentialStore.loadConnection(forEndpointKey: targetEndpoint.endpointKey)
            } else {
                guard let savedKey = try credentialStore.loadActiveEndpointKey(),
                      let savedRecord = try credentialStore.loadConnection(forEndpointKey: savedKey)
                else {
                    cachedSavedEndpointKey = nil
                    hasSavedConnection = false
                    throw T3Error.noSavedConnection
                }

                cachedSavedEndpointKey = savedKey
                hasSavedConnection = true

                let savedEndpoint = try T3EndpointPolicy.validateMCPEndpoint(
                    urlString: savedRecord.endpointURL,
                    isT3Connect: savedRecord.isT3Connect
                )

                // Never silently switch to a changed endpoint during non-interactive reconnect.
                if let pending = pendingDiscoveredEndpoint, pending.endpointKey != savedEndpoint.endpointKey {
                    throw T3Error.endpointChanged(
                        savedLabel: savedEndpoint.displayLabel,
                        discoveredLabel: pending.displayLabel
                    )
                }

                targetEndpoint = savedEndpoint
                existingRecord = savedRecord
            }

            targetEndpointForCleanup = targetEndpoint

            // Establish credentials + MCP initialization
            let (connectionRecord, initResult) = try await authenticateAndInitialize(
                endpoint: targetEndpoint,
                existingRecord: existingRecord,
                interactive: interactive,
                generation: generation
            )
            try ensureSameGeneration(generation)

            // Complete MCP handshake with notifications/initialized
            try await mcpTransport.sendInitializedNotification(
                endpoint: targetEndpoint,
                sessionID: initResult.sessionID,
                protocolVersion: initResult.protocolVersion,
                accessToken: connectionRecord.accessToken,
                timeout: timeouts.mcpInitializeSeconds
            )
            try ensureSameGeneration(generation)

            // Fetch full paginated tools/list (reinitializing once if session expired immediately)
            var currentInit = initResult
            var toolsOutcome = try await mcpTransport.listTools(
                endpoint: targetEndpoint,
                sessionID: currentInit.sessionID,
                protocolVersion: currentInit.protocolVersion,
                accessToken: connectionRecord.accessToken,
                timeout: timeouts.mcpInitializeSeconds
            )
            try ensureSameGeneration(generation)

            if case .sessionNotFound = toolsOutcome {
                let reinit = try await mcpTransport.initialize(
                    endpoint: targetEndpoint,
                    accessToken: connectionRecord.accessToken,
                    timeout: timeouts.mcpInitializeSeconds
                )
                try ensureSameGeneration(generation)
                guard case .initialized(let freshInit) = reinit else {
                    throw T3Error.authorizationExpired
                }
                currentInit = freshInit
                try await mcpTransport.sendInitializedNotification(
                    endpoint: targetEndpoint,
                    sessionID: currentInit.sessionID,
                    protocolVersion: currentInit.protocolVersion,
                    accessToken: connectionRecord.accessToken,
                    timeout: timeouts.mcpInitializeSeconds
                )
                try ensureSameGeneration(generation)
                toolsOutcome = try await mcpTransport.listTools(
                    endpoint: targetEndpoint,
                    sessionID: currentInit.sessionID,
                    protocolVersion: currentInit.protocolVersion,
                    accessToken: connectionRecord.accessToken,
                    timeout: timeouts.mcpInitializeSeconds
                )
                try ensureSameGeneration(generation)
            }

            let tools: [T3ToolDescriptor]
            switch toolsOutcome {
            case .tools(let list):
                tools = list
            case .unauthorized:
                throw T3Error.authorizationExpired
            case .sessionNotFound:
                connectionState = .sessionExpired
                throw T3Error.sessionExpired(reinitialized: false)
            }

            // Persist confirmed endpoint + scoped credentials only after successful MCP handshake
            try credentialStore.saveConnection(connectionRecord)
            try credentialStore.saveActiveEndpointKey(targetEndpoint.endpointKey)

            cachedSavedEndpointKey = targetEndpoint.endpointKey
            activeEndpoint = targetEndpoint
            activeConnection = connectionRecord
            sessionID = currentInit.sessionID
            negotiatedProtocolVersion = currentInit.protocolVersion
            connectionKind = targetEndpoint.connectionKind
            connectedLabel = targetEndpoint.displayLabel
            grantedScope = connectionRecord.grantedScope
            serverInfo = currentInit.serverInfo
            availableTools = tools
            tokenExpiresAt = connectionRecord.expiresAt
            hasSavedConnection = true
            connectionState = .connected
            lastErrorDescription = nil

            return tools.map(\.name)
        } catch {
            let t3Error = mapError(error)
            if generation == connectionGeneration {
                switch t3Error {
                case .authorizationExpired:
                    dropExpiredAuthorization(forEndpointKey: targetEndpointForCleanup?.endpointKey, bumpGeneration: false)
                case .authorizationRequired, .noSavedConnection:
                    lastErrorDescription = t3Error.localizedDescription
                    if connectionState != .disconnected {
                        connectionState = .authorizationExpired
                    }
                case .authorizationCancelled:
                    lastErrorDescription = t3Error.localizedDescription
                    connectionState = .disconnected
                case .sessionExpired:
                    lastErrorDescription = t3Error.localizedDescription
                    connectionState = .sessionExpired
                default:
                    lastErrorDescription = t3Error.localizedDescription
                    connectionState = .failed
                }
            }
            throw t3Error
        }
    }

    /// Invokes an MCP tool by name with JSON-compatible arguments.
    /// Returns `structuredContent` or parsed JSON from `content` text, throws on `isError`, and sanitizes output.
    /// Never automatically retries mutations or unannotated tools on timeout, transport failure, 401, or 404.
    public func call(_ name: String, arguments: [String: Any]) async throws -> [String: Any] {
        let generation = connectionGeneration
        guard connectionState == .connected,
              let endpoint = activeEndpoint,
              let protocolVersion = negotiatedProtocolVersion
        else {
            throw T3Error.notConnected
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw T3Error.invalidArguments(reason: "Tool name must not be empty.")
        }
        guard JSONSerialization.isValidJSONObject(arguments) else {
            throw T3Error.invalidArguments(reason: "Tool arguments must be JSON-serializable.")
        }

        // Fail-closed: only replay across a 404 session re-init if the server explicitly annotated the tool read-only.
        let isExplicitlyReadOnly = availableTools.first(where: { $0.name == trimmedName })
            .map { $0.readOnlyHint && ($0.destructiveHint != true) } ?? false

        let sentSessionID = sessionID
        let extraSecrets: [String] = [activeConnection?.refreshToken, sentSessionID].compactMap { $0 }

        do {
            let outcome = try await mcpTransport.callTool(
                name: trimmedName,
                arguments: arguments,
                endpoint: endpoint,
                sessionID: sentSessionID,
                protocolVersion: protocolVersion,
                accessToken: activeConnection?.accessToken,
                extraSecretsToRedact: extraSecrets,
                timeout: timeouts.mcpCallSeconds
            )
            try ensureSameGeneration(generation)

            switch outcome {
            case .success(let payload):
                return payload

            case .unauthorized:
                dropExpiredAuthorization(forEndpointKey: endpoint.endpointKey, bumpGeneration: true)
                throw T3Error.authorizationExpired

            case .sessionNotFound:
                // Per MCP Streamable HTTP spec, HTTP 404 for an established Mcp-Session-Id means session expired.
                // Coalesce simultaneous 404 reinits keyed to the stale session ID.
                let reinitOutcome = await coalescedSessionReinitialize(
                    endpoint: endpoint,
                    staleSessionID: sentSessionID,
                    generation: generation
                )

                switch reinitOutcome {
                case .unauthorized:
                    throw T3Error.authorizationExpired
                case .cancelled:
                    throw T3Error.authorizationCancelled
                case .failed:
                    try ensureSameGeneration(generation)
                    connectionState = .sessionExpired
                    lastErrorDescription = T3Error.sessionExpired(reinitialized: false).localizedDescription
                    throw T3Error.sessionExpired(reinitialized: false)
                case .reinitialized:
                    try ensureSameGeneration(generation)
                }

                // NEVER auto-retry mutations or unannotated tools!
                guard isExplicitlyReadOnly else {
                    let err = T3Error.sessionExpired(reinitialized: true)
                    lastErrorDescription = err.localizedDescription
                    throw err
                }

                // Explicitly read-only tool: safe to replay once on the fresh session.
                let replaySecrets: [String] = [activeConnection?.refreshToken, sentSessionID, sessionID].compactMap { $0 }
                let replayOutcome = try await mcpTransport.callTool(
                    name: trimmedName,
                    arguments: arguments,
                    endpoint: endpoint,
                    sessionID: sessionID,
                    protocolVersion: negotiatedProtocolVersion ?? protocolVersion,
                    accessToken: activeConnection?.accessToken,
                    extraSecretsToRedact: replaySecrets,
                    timeout: timeouts.mcpCallSeconds
                )
                try ensureSameGeneration(generation)

                switch replayOutcome {
                case .success(let payload):
                    return payload
                case .unauthorized:
                    dropExpiredAuthorization(forEndpointKey: endpoint.endpointKey, bumpGeneration: true)
                    throw T3Error.authorizationExpired
                case .sessionNotFound:
                    sessionID = nil
                    connectionState = .sessionExpired
                    throw T3Error.sessionExpired(reinitialized: false)
                }
            }
        } catch {
            let t3Error = mapError(error)
            if generation == connectionGeneration {
                lastErrorDescription = t3Error.localizedDescription
            }
            throw t3Error
        }
    }

    /// Explicitly disconnects, cancels any active OAuth consent or HTTP work, clears all in-memory session state,
    /// and deletes all persisted scoped credentials from Keychain. Surfaces Keychain deletion errors via
    /// `connectionState = .failed` and `lastErrorDescription` rather than silently ignoring them.
    public func disconnect() {
        connectionGeneration &+= 1
        discoveryGeneration &+= 1
        stateBeforeDiscovery = nil
        inFlightSessionReinit?.task.cancel()
        inFlightSessionReinit = nil
        oauthClient.cancelInteractiveAuthorization()
        httpTransport.cancelAllAndReset()

        pendingDiscoveredEndpoint = nil
        activeEndpoint = nil
        activeConnection = nil
        sessionID = nil
        negotiatedProtocolVersion = nil

        connectionKind = nil
        discoveredLabel = nil
        connectedLabel = nil
        grantedScope = nil
        serverInfo = nil
        availableTools = []
        tokenExpiresAt = nil

        do {
            try credentialStore.deleteAll()
            cachedSavedEndpointKey = nil
            hasSavedConnection = false
            connectionState = .disconnected
            lastErrorDescription = nil
        } catch {
            let t3Error = mapError(error)
            connectionState = .failed
            lastErrorDescription = t3Error.localizedDescription
        }
    }

    // MARK: - Private Helpers

    private func authenticateAndInitialize(
        endpoint: T3Endpoint,
        existingRecord: T3StoredConnection?,
        interactive: Bool,
        generation: UInt64
    ) async throws -> (T3StoredConnection, MCPInitializeResult) {
        var currentRecord = existingRecord
        var attemptedRefresh = false

        // Step 1: If we have an expired bearer token with a refresh token, refresh silently first.
        if let record = currentRecord, record.authMode == .oauthBearer, record.isAccessTokenExpired() {
            if record.refreshToken != nil {
                attemptedRefresh = true
                connectionState = .authenticating
                if let refreshed = try? await oauthClient.refreshAccessToken(
                    endpoint: endpoint,
                    connection: record,
                    timeout: timeouts.oauthHTTPSeconds
                ) {
                    try ensureSameGeneration(generation)
                    let updated = makeStoredConnection(endpoint: endpoint, token: refreshed)
                    try credentialStore.saveConnection(updated)
                    currentRecord = updated
                } else if !interactive {
                    throw T3Error.authorizationExpired
                } else {
                    try? credentialStore.deleteConnection(forEndpointKey: endpoint.endpointKey)
                    currentRecord = nil
                }
            } else if !interactive {
                throw T3Error.authorizationExpired
            } else {
                try? credentialStore.deleteConnection(forEndpointKey: endpoint.endpointKey)
                currentRecord = nil
            }
        }

        // Step 2: Attempt MCP initialize with existing token (or unauthenticated probe when interactive)
        connectionState = .connecting
        let initialOutcome = try await mcpTransport.initialize(
            endpoint: endpoint,
            accessToken: currentRecord?.accessToken,
            timeout: timeouts.mcpInitializeSeconds
        )
        try ensureSameGeneration(generation)

        switch initialOutcome {
        case .initialized(let initResult):
            if let existing = currentRecord {
                return (existing, initResult)
            }
            // Server permitted unauthenticated MCP (e.g. local synthetic server during interactive connect)
            let unauthRecord = T3StoredConnection(
                endpointKey: endpoint.endpointKey,
                endpointURL: endpoint.url.absoluteString,
                isT3Connect: endpoint.connectionKind == .t3Connect,
                authMode: .none,
                issuer: nil,
                tokenEndpoint: nil,
                clientID: nil,
                accessToken: nil,
                refreshToken: nil,
                expiresAt: nil,
                grantedScope: nil,
                resourceURI: nil,
                savedAt: Date()
            )
            return (unauthRecord, initResult)

        case .unauthorized(let wwwAuthenticate):
            // Try one silent refresh if we had a refresh token and hadn't just refreshed
            if !attemptedRefresh, let record = currentRecord, record.refreshToken != nil {
                connectionState = .authenticating
                if let refreshed = try? await oauthClient.refreshAccessToken(
                    endpoint: endpoint,
                    connection: record,
                    timeout: timeouts.oauthHTTPSeconds
                ) {
                    try ensureSameGeneration(generation)
                    let updated = makeStoredConnection(endpoint: endpoint, token: refreshed)
                    connectionState = .connecting
                    let retryOutcome = try await mcpTransport.initialize(
                        endpoint: endpoint,
                        accessToken: updated.accessToken,
                        timeout: timeouts.mcpInitializeSeconds
                    )
                    try ensureSameGeneration(generation)
                    if case .initialized(let initResult) = retryOutcome {
                        return (updated, initResult)
                    }
                }
            }

            guard interactive else {
                throw T3Error.authorizationExpired
            }

            // Drop rejected stored credentials before starting fresh interactive consent.
            if currentRecord != nil {
                try? credentialStore.deleteConnection(forEndpointKey: endpoint.endpointKey)
                if cachedSavedEndpointKey == endpoint.endpointKey {
                    cachedSavedEndpointKey = nil
                }
                hasSavedConnection = false
            }

            // Step 3: Full interactive OAuth 2.1 PKCE + DCR + loopback callback consent
            connectionState = .authenticating
            let tokenResult = try await oauthClient.authorize(
                endpoint: endpoint,
                wwwAuthenticateHeader: wwwAuthenticate,
                timeouts: timeouts
            )
            try ensureSameGeneration(generation)

            let freshRecord = makeStoredConnection(endpoint: endpoint, token: tokenResult)
            connectionState = .connecting
            let authedOutcome = try await mcpTransport.initialize(
                endpoint: endpoint,
                accessToken: freshRecord.accessToken,
                timeout: timeouts.mcpInitializeSeconds
            )
            try ensureSameGeneration(generation)

            switch authedOutcome {
            case .initialized(let initResult):
                return (freshRecord, initResult)
            case .unauthorized:
                throw T3Error.authorizationExpired
            }
        }
    }

    /// Coalesces simultaneous 404 session re-initialization attempts keyed to `(generation, staleSessionID)`.
    private func coalescedSessionReinitialize(
        endpoint: T3Endpoint,
        staleSessionID: String?,
        generation: UInt64
    ) async -> SessionReinitOutcome {
        guard generation == connectionGeneration else { return .cancelled }
        guard let staleSessionID, !staleSessionID.isEmpty else { return .failed }

        // If another call already rotated the session to a fresh ID, do not re-initialize again.
        if let currentSession = sessionID, currentSession != staleSessionID {
            return .reinitialized
        }

        let key = SessionReinitKey(generation: generation, staleSessionID: staleSessionID)
        if let existing = inFlightSessionReinit, existing.key == key {
            return await existing.task.value
        }

        sessionID = nil
        let accessToken = activeConnection?.accessToken
        let task = Task<SessionReinitOutcome, Never> { @MainActor [weak self] in
            guard let self else { return .cancelled }
            defer {
                if self.inFlightSessionReinit?.key == key {
                    self.inFlightSessionReinit = nil
                }
            }
            do {
                let outcome = try await self.mcpTransport.initialize(
                    endpoint: endpoint,
                    accessToken: accessToken,
                    timeout: self.timeouts.mcpInitializeSeconds
                )
                guard generation == self.connectionGeneration else { return .cancelled }
                switch outcome {
                case .unauthorized:
                    self.dropExpiredAuthorization(forEndpointKey: endpoint.endpointKey, bumpGeneration: true)
                    return .unauthorized
                case .initialized(let freshInit):
                    try await self.mcpTransport.sendInitializedNotification(
                        endpoint: endpoint,
                        sessionID: freshInit.sessionID,
                        protocolVersion: freshInit.protocolVersion,
                        accessToken: accessToken,
                        timeout: self.timeouts.mcpInitializeSeconds
                    )
                    guard generation == self.connectionGeneration else { return .cancelled }
                    self.sessionID = freshInit.sessionID
                    self.negotiatedProtocolVersion = freshInit.protocolVersion
                    self.serverInfo = freshInit.serverInfo
                    return .reinitialized
                }
            } catch T3Error.authorizationExpired {
                if generation == self.connectionGeneration {
                    self.dropExpiredAuthorization(forEndpointKey: endpoint.endpointKey, bumpGeneration: true)
                }
                return .unauthorized
            } catch {
                if generation != self.connectionGeneration {
                    return .cancelled
                }
                return .failed
            }
        }

        inFlightSessionReinit = (key: key, task: task)
        return await task.value
    }

    private func dropExpiredAuthorization(forEndpointKey endpointKey: String?, bumpGeneration: Bool) {
        if bumpGeneration {
            connectionGeneration &+= 1
        }
        inFlightSessionReinit?.task.cancel()
        inFlightSessionReinit = nil

        activeEndpoint = nil
        activeConnection = nil
        sessionID = nil
        negotiatedProtocolVersion = nil
        connectionKind = nil
        connectedLabel = nil
        grantedScope = nil
        serverInfo = nil
        availableTools = []
        tokenExpiresAt = nil

        var deleteFailure: T3Error?
        if let endpointKey {
            do {
                try credentialStore.deleteConnection(forEndpointKey: endpointKey)
                if cachedSavedEndpointKey == endpointKey {
                    cachedSavedEndpointKey = nil
                }
                hasSavedConnection = false
            } catch {
                deleteFailure = mapError(error)
            }
        } else {
            hasSavedConnection = false
        }

        connectionState = .authorizationExpired
        if let deleteFailure {
            lastErrorDescription = "\(T3Error.authorizationExpired.localizedDescription) (\(deleteFailure.localizedDescription))"
        } else {
            lastErrorDescription = T3Error.authorizationExpired.localizedDescription
        }
    }

    private func makeStoredConnection(endpoint: T3Endpoint, token: OAuthTokenResult) -> T3StoredConnection {
        T3StoredConnection(
            endpointKey: endpoint.endpointKey,
            endpointURL: endpoint.url.absoluteString,
            isT3Connect: endpoint.connectionKind == .t3Connect,
            authMode: .oauthBearer,
            issuer: token.issuer,
            tokenEndpoint: token.tokenEndpoint,
            clientID: token.clientID,
            accessToken: token.accessToken,
            refreshToken: token.refreshToken,
            expiresAt: token.expiresAt,
            grantedScope: token.grantedScope,
            resourceURI: token.resourceURI,
            savedAt: Date()
        )
    }

    private func ensureSameGeneration(_ generation: UInt64) throws {
        if generation != connectionGeneration {
            throw T3Error.authorizationCancelled
        }
    }

    private func mapError(_ error: Error) -> T3Error {
        if let t3 = error as? T3Error {
            return t3
        }
        if error is CancellationError {
            return .authorizationCancelled
        }
        return .transportFailed(reason: "Unexpected failure.")
    }
}
