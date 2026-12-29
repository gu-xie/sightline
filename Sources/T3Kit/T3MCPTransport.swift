import Foundation

/// Outcome of an MCP `initialize` attempt, separating HTTP 401 auth challenges cleanly from transport errors.
internal enum MCPInitializeOutcome: Sendable {
    case initialized(MCPInitializeResult)
    case unauthorized(wwwAuthenticate: String?)
}

internal struct MCPInitializeResult: Sendable {
    let sessionID: String?
    let protocolVersion: String
    let serverInfo: T3ServerInfo
}

/// Low-level outcome for post-initialization MCP RPC calls, separating 401 (auth) and 404 (session expiry).
internal enum MCPRPCOutcome {
    case result([String: Any])
    case unauthorized(wwwAuthenticate: String?)
    case sessionNotFound
}

/// Real MCP Streamable HTTP transport (`initialize`, `notifications/initialized`, `tools/list`, `tools/call`)
/// supporting both `application/json` and `text/event-stream` (SSE) responses.
internal final class T3MCPTransport: @unchecked Sendable {
    static let preferredProtocolVersion = "2025-06-18"
    static let clientName = "Sightline"
    static let clientVersion = "1.0.0"
    private static let maxToolListPages = 50

    private let http: T3HTTPTransport
    private let idLock = NSLock()
    private var nextRequestID: Int = 1

    init(http: T3HTTPTransport) {
        self.http = http
    }

    private func allocateRequestID() -> Int {
        idLock.lock()
        defer { idLock.unlock() }
        let id = nextRequestID
        nextRequestID += 1
        return id
    }

    // MARK: - Handshake

    func initialize(
        endpoint: T3Endpoint,
        accessToken: String?,
        timeout: TimeInterval
    ) async throws -> MCPInitializeOutcome {
        let requestID = allocateRequestID()
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestID,
            "method": "initialize",
            "params": [
                "protocolVersion": Self.preferredProtocolVersion,
                "capabilities": [String: Any](),
                "clientInfo": [
                    "name": Self.clientName,
                    "version": Self.clientVersion,
                ],
            ],
        ]

        let response = try await postJSONRPC(
            payload: payload,
            expectedResponseID: requestID,
            endpoint: endpoint,
            sessionID: nil,
            protocolVersion: nil,
            accessToken: accessToken,
            timeout: timeout
        )

        if response.statusCode == 401 {
            return .unauthorized(wwwAuthenticate: response.header("www-authenticate"))
        }

        guard (200..<300).contains(response.statusCode) else {
            throw T3Error.httpError(statusCode: response.statusCode)
        }

        let sessionID = response.header("mcp-session-id").flatMap { $0.isEmpty ? nil : $0 }
        let redactList = secrets(endpoint: endpoint, sessionID: sessionID, token: accessToken)
        let result = try extractJSONRPCResult(from: response, expectedID: requestID, secretsToRedact: redactList)

        let negotiatedVersion = (result["protocolVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.preferredProtocolVersion

        let rawServerInfo = result["serverInfo"] as? [String: Any]
        let serverName = T3Sanitizer.sanitizeText(
            (rawServerInfo?["name"] as? String) ?? "T3 Code",
            maxLength: 128,
            redacting: redactList
        )
        let serverVersion = (rawServerInfo?["version"] as? String).map {
            T3Sanitizer.sanitizeText($0, maxLength: 64, redacting: redactList)
        }

        return .initialized(MCPInitializeResult(
            sessionID: sessionID,
            protocolVersion: negotiatedVersion,
            serverInfo: T3ServerInfo(
                name: serverName,
                version: serverVersion,
                protocolVersion: negotiatedVersion
            )
        ))
    }

    func sendInitializedNotification(
        endpoint: T3Endpoint,
        sessionID: String?,
        protocolVersion: String,
        accessToken: String?,
        timeout: TimeInterval
    ) async throws {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
        ]

        let response = try await postJSONRPC(
            payload: payload,
            expectedResponseID: nil,
            endpoint: endpoint,
            sessionID: sessionID,
            protocolVersion: protocolVersion,
            accessToken: accessToken,
            timeout: timeout
        )

        if response.statusCode == 401 {
            throw T3Error.authorizationExpired
        }
        if response.statusCode == 404 && sessionID != nil {
            throw T3Error.sessionExpired(reinitialized: false)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw T3Error.httpError(statusCode: response.statusCode)
        }
    }

    // MARK: - tools/list (paginated)

    enum ToolListOutcome: Sendable {
        case tools([T3ToolDescriptor])
        case unauthorized(wwwAuthenticate: String?)
        case sessionNotFound
    }

    func listTools(
        endpoint: T3Endpoint,
        sessionID: String?,
        protocolVersion: String,
        accessToken: String?,
        timeout: TimeInterval
    ) async throws -> ToolListOutcome {
        var allTools: [T3ToolDescriptor] = []
        var cursor: String? = nil
        var seenCursors = Set<String>()

        for _ in 0..<Self.maxToolListPages {
            let requestID = allocateRequestID()
            var payload: [String: Any] = [
                "jsonrpc": "2.0",
                "id": requestID,
                "method": "tools/list",
            ]
            if let cursor {
                payload["params"] = ["cursor": cursor]
            } else {
                payload["params"] = [String: Any]()
            }

            let redactList = secrets(endpoint: endpoint, sessionID: sessionID, token: accessToken)
            let outcome = try await executeRPC(
                payload: payload,
                expectedID: requestID,
                endpoint: endpoint,
                sessionID: sessionID,
                protocolVersion: protocolVersion,
                accessToken: accessToken,
                secretsToRedact: redactList,
                timeout: timeout
            )

            switch outcome {
            case .unauthorized(let wwwAuth):
                return .unauthorized(wwwAuthenticate: wwwAuth)
            case .sessionNotFound:
                return .sessionNotFound
            case .result(let result):
                if let rawTools = result["tools"] as? [[String: Any]] {
                    for rawTool in rawTools {
                        if let descriptor = parseToolDescriptor(rawTool, secretsToRedact: redactList) {
                            allTools.append(descriptor)
                        }
                    }
                }
                if let nextCursor = result["nextCursor"] as? String, !nextCursor.isEmpty {
                    guard seenCursors.insert(nextCursor).inserted else {
                        break
                    }
                    cursor = nextCursor
                } else {
                    return .tools(allTools)
                }
            }
        }

        return .tools(allTools)
    }

    // MARK: - tools/call

    enum ToolCallOutcome {
        case success([String: Any])
        case unauthorized(wwwAuthenticate: String?)
        case sessionNotFound
    }

    func callTool(
        name: String,
        arguments: [String: Any],
        endpoint: T3Endpoint,
        sessionID: String?,
        protocolVersion: String,
        accessToken: String?,
        extraSecretsToRedact: [String],
        timeout: TimeInterval
    ) async throws -> ToolCallOutcome {
        let requestID = allocateRequestID()
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestID,
            "method": "tools/call",
            "params": [
                "name": name,
                "arguments": arguments,
            ],
        ]

        let redactList = secrets(endpoint: endpoint, sessionID: sessionID, token: accessToken) + extraSecretsToRedact
        let outcome = try await executeRPC(
            payload: payload,
            expectedID: requestID,
            endpoint: endpoint,
            sessionID: sessionID,
            protocolVersion: protocolVersion,
            accessToken: accessToken,
            secretsToRedact: redactList,
            timeout: timeout
        )

        switch outcome {
        case .unauthorized(let wwwAuth):
            return .unauthorized(wwwAuthenticate: wwwAuth)
        case .sessionNotFound:
            return .sessionNotFound
        case .result(let result):
            let parsed = try Self.extractToolCallPayload(
                result: result,
                toolName: name,
                secretsToRedact: redactList
            )
            return .success(parsed)
        }
    }

    // MARK: - Shared JSON-RPC / Streamable HTTP Execution

    private func executeRPC(
        payload: [String: Any],
        expectedID: Int,
        endpoint: T3Endpoint,
        sessionID: String?,
        protocolVersion: String,
        accessToken: String?,
        secretsToRedact: [String],
        timeout: TimeInterval
    ) async throws -> MCPRPCOutcome {
        let response = try await postJSONRPC(
            payload: payload,
            expectedResponseID: expectedID,
            endpoint: endpoint,
            sessionID: sessionID,
            protocolVersion: protocolVersion,
            accessToken: accessToken,
            timeout: timeout
        )

        if response.statusCode == 401 {
            return .unauthorized(wwwAuthenticate: response.header("www-authenticate"))
        }
        if response.statusCode == 404 && sessionID != nil {
            return .sessionNotFound
        }
        guard (200..<300).contains(response.statusCode) else {
            throw T3Error.httpError(statusCode: response.statusCode)
        }

        let result = try extractJSONRPCResult(
            from: response,
            expectedID: expectedID,
            secretsToRedact: secretsToRedact
        )
        return .result(result)
    }

    private func postJSONRPC(
        payload: [String: Any],
        expectedResponseID: Int?,
        endpoint: T3Endpoint,
        sessionID: String?,
        protocolVersion: String?,
        accessToken: String?,
        timeout: TimeInterval
    ) async throws -> T3HTTPResponse {
        guard JSONSerialization.isValidJSONObject(payload) else {
            throw T3Error.invalidArguments(reason: "Request payload contains non-JSON values.")
        }
        let body: Data
        do {
            body = try JSONSerialization.data(withJSONObject: payload)
        } catch {
            throw T3Error.invalidArguments(reason: "Failed to serialize JSON-RPC request.")
        }

        var headers: [String: String] = [
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        ]
        if let accessToken, !accessToken.isEmpty {
            headers["Authorization"] = "Bearer \(accessToken)"
        }
        if let sessionID, !sessionID.isEmpty {
            headers["Mcp-Session-Id"] = sessionID
        }
        if let protocolVersion, !protocolVersion.isEmpty {
            headers["MCP-Protocol-Version"] = protocolVersion
        }

        let stopCondition: (@Sendable (SSEEvent) -> Bool)?
        if let expectedID = expectedResponseID {
            stopCondition = { @Sendable event in
                Self.sseEventMatchesJSONRPCID(event, expectedID: expectedID)
            }
        } else {
            stopCondition = nil
        }

        return try await http.send(
            url: endpoint.url,
            method: "POST",
            headers: headers,
            body: body,
            timeout: timeout,
            sseStopCondition: stopCondition
        )
    }

    // MARK: - Response Parsing (JSON & SSE)

    internal func extractJSONRPCResult(
        from response: T3HTTPResponse,
        expectedID: Int,
        secretsToRedact: [String]
    ) throws -> [String: Any] {
        let contentType = (response.contentType ?? "").lowercased()

        let envelope: [String: Any]
        if contentType.contains("text/event-stream") {
            envelope = try extractMatchingSSEEnvelope(from: response.body, expectedID: expectedID)
        } else {
            guard !response.body.isEmpty else {
                throw T3Error.malformedResponse(reason: "Server returned an empty JSON-RPC body.")
            }
            guard let parsed = try? JSONSerialization.jsonObject(with: response.body) else {
                throw T3Error.malformedResponse(reason: "Server returned invalid JSON.")
            }
            if let dict = parsed as? [String: Any] {
                envelope = dict
            } else if let batch = parsed as? [[String: Any]],
                      let matching = batch.first(where: { Self.matchesJSONRPCID($0["id"], expectedID: expectedID) }) {
                envelope = matching
            } else {
                throw T3Error.malformedResponse(reason: "JSON-RPC response did not match expected request ID.")
            }
        }

        if envelope["id"] != nil && !Self.matchesJSONRPCID(envelope["id"], expectedID: expectedID) {
            throw T3Error.malformedResponse(reason: "JSON-RPC response ID mismatch.")
        }

        if let rpcError = envelope["error"] as? [String: Any] {
            let code = (rpcError["code"] as? NSNumber)?.intValue ?? -32603
            let rawMessage = (rpcError["message"] as? String) ?? "Unknown RPC error"
            let cleanMessage = T3Sanitizer.sanitizeText(rawMessage, maxLength: 512, redacting: secretsToRedact)
            throw T3Error.rpcError(code: code, message: cleanMessage)
        }

        guard let result = envelope["result"] as? [String: Any] else {
            throw T3Error.malformedResponse(reason: "JSON-RPC response missing 'result' object.")
        }
        return result
    }

    private func extractMatchingSSEEnvelope(from body: Data, expectedID: Int) throws -> [String: Any] {
        let events = try SSEParser.parse(body)
        var lastErrorEnvelope: [String: Any]?

        for event in events {
            let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
                continue
            }
            guard let parsed = try? JSONSerialization.jsonObject(with: data) else {
                continue
            }
            if let dict = parsed as? [String: Any] {
                if Self.matchesJSONRPCID(dict["id"], expectedID: expectedID) {
                    return dict
                }
                if dict["error"] != nil && dict["id"] == nil {
                    lastErrorEnvelope = dict
                }
            } else if let batch = parsed as? [[String: Any]] {
                if let matching = batch.first(where: { Self.matchesJSONRPCID($0["id"], expectedID: expectedID) }) {
                    return matching
                }
            }
        }

        if let lastErrorEnvelope {
            return lastErrorEnvelope
        }
        throw T3Error.malformedResponse(reason: "SSE stream ended without a matching JSON-RPC response.")
    }

    internal static func sseEventMatchesJSONRPCID(_ event: SSEEvent, expectedID: Int) -> Bool {
        let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data)
        else {
            return false
        }
        if let dict = parsed as? [String: Any] {
            return matchesJSONRPCID(dict["id"], expectedID: expectedID)
        }
        if let batch = parsed as? [[String: Any]] {
            return batch.contains { matchesJSONRPCID($0["id"], expectedID: expectedID) }
        }
        return false
    }

    internal static func matchesJSONRPCID(_ rawID: Any?, expectedID: Int) -> Bool {
        if let intID = rawID as? Int {
            return intID == expectedID
        }
        if let numID = rawID as? NSNumber, CFGetTypeID(numID) != CFBooleanGetTypeID() {
            return numID.intValue == expectedID
        }
        if let strID = rawID as? String {
            return strID == String(expectedID)
        }
        return false
    }

    // MARK: - Tool Result Extraction & Sanitization

    internal static func extractToolCallPayload(
        result: [String: Any],
        toolName: String,
        secretsToRedact: [String]
    ) throws -> [String: Any] {
        let isError = (result["isError"] as? Bool) ?? false
        let textBlocks = extractTextBlocks(from: result["content"])

        if isError {
            let errorMessage: String
            if !textBlocks.isEmpty {
                errorMessage = textBlocks.joined(separator: "\n")
            } else if let structured = result["structuredContent"] as? [String: Any],
                      let msg = (structured["error"] as? String) ?? (structured["message"] as? String) {
                errorMessage = msg
            } else {
                errorMessage = "Tool execution failed."
            }
            let sanitized = T3Sanitizer.sanitizeText(errorMessage, maxLength: 512, redacting: secretsToRedact)
            throw T3Error.toolError(toolName: toolName, message: sanitized)
        }

        // Priority 1: structuredContent dictionary
        if let structured = result["structuredContent"] as? [String: Any] {
            return T3Sanitizer.sanitizeDictionary(structured, redacting: secretsToRedact)
        }

        // Priority 2: parse content text blocks as JSON dictionary when structuredContent is absent
        if !textBlocks.isEmpty {
            let combined = textBlocks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = combined.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) {
                if let dict = parsed as? [String: Any] {
                    return T3Sanitizer.sanitizeDictionary(dict, redacting: secretsToRedact)
                }
                if let array = parsed as? [Any] {
                    return T3Sanitizer.sanitizeDictionary(["items": array], redacting: secretsToRedact)
                }
            }
            return T3Sanitizer.sanitizeDictionary(["text": combined], redacting: secretsToRedact)
        }

        return [:]
    }

    private static func extractTextBlocks(from rawContent: Any?) -> [String] {
        guard let blocks = rawContent as? [[String: Any]] else {
            return []
        }
        var texts: [String] = []
        for block in blocks {
            let type = (block["type"] as? String)?.lowercased()
            if type == "text" || type == nil, let text = block["text"] as? String {
                texts.append(text)
            }
        }
        return texts
    }

    private func parseToolDescriptor(_ raw: [String: Any], secretsToRedact: [String]) -> T3ToolDescriptor? {
        guard let rawName = raw["name"] as? String, !rawName.isEmpty else {
            return nil
        }
        let name = T3Sanitizer.sanitizeText(rawName, maxLength: 128, redacting: secretsToRedact)
        let description = (raw["description"] as? String).map {
            T3Sanitizer.sanitizeText($0, maxLength: 2_048, redacting: secretsToRedact)
        }

        let annotations = raw["annotations"] as? [String: Any]
        let readOnlyHint = (annotations?["readOnlyHint"] as? Bool) ?? false
        let destructiveHint = annotations?["destructiveHint"] as? Bool
        let idempotentHint = annotations?["idempotentHint"] as? Bool

        var schemaJSON: String?
        if let schema = raw["inputSchema"],
           JSONSerialization.isValidJSONObject(schema),
           let data = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            schemaJSON = T3Sanitizer.sanitizeText(str, maxLength: 32_768, redacting: secretsToRedact)
        }

        return T3ToolDescriptor(
            name: name,
            description: description,
            readOnlyHint: readOnlyHint,
            destructiveHint: destructiveHint,
            idempotentHint: idempotentHint,
            inputSchemaJSON: schemaJSON
        )
    }

    private func secrets(endpoint: T3Endpoint, sessionID: String?, token: String?) -> [String] {
        var list: [String] = [endpoint.url.absoluteString]
        list.append(contentsOf: endpoint.sensitivePathComponents)
        if let sessionID, !sessionID.isEmpty {
            list.append(sessionID)
        }
        if let token, !token.isEmpty {
            list.append(token)
        }
        return list
    }
}
