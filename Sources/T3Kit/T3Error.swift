import Foundation

/// High-level lifecycle state of ``T3Client``.
public enum T3ConnectionState: String, Sendable, Equatable {
    case disconnected
    case discovering
    case authenticating
    case connecting
    case connected
    case authorizationExpired
    case sessionExpired
    case failed
}

/// Transport classification for a discovered or connected T3 Code MCP endpoint.
public enum T3ConnectionKind: String, Sendable, Equatable {
    case localLoopback
    case t3Connect
    case remoteHTTPS
}

/// Metadata for a single MCP tool exposed by the connected T3 Code server.
public struct T3ToolDescriptor: Sendable, Equatable {
    public let name: String
    public let description: String?
    public let readOnlyHint: Bool
    public let destructiveHint: Bool?
    public let idempotentHint: Bool?
    public let inputSchemaJSON: String?

    public init(
        name: String,
        description: String? = nil,
        readOnlyHint: Bool = false,
        destructiveHint: Bool? = nil,
        idempotentHint: Bool? = nil,
        inputSchemaJSON: String? = nil
    ) {
        self.name = name
        self.description = description
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.inputSchemaJSON = inputSchemaJSON
    }
}

/// Server identity negotiated during MCP `initialize`.
public struct T3ServerInfo: Sendable, Equatable {
    public let name: String
    public let version: String?
    public let protocolVersion: String

    public init(name: String, version: String?, protocolVersion: String) {
        self.name = name
        self.version = version
        self.protocolVersion = protocolVersion
    }
}

/// Timeout configuration for discovery, OAuth, and MCP calls.
public struct T3Timeouts: Sendable, Equatable {
    public var discoverySeconds: TimeInterval
    public var oauthHTTPSeconds: TimeInterval
    public var interactiveConsentSeconds: TimeInterval
    public var mcpInitializeSeconds: TimeInterval
    public var mcpCallSeconds: TimeInterval

    public init(
        discoverySeconds: TimeInterval = 5.0,
        oauthHTTPSeconds: TimeInterval = 15.0,
        interactiveConsentSeconds: TimeInterval = 180.0,
        mcpInitializeSeconds: TimeInterval = 15.0,
        mcpCallSeconds: TimeInterval = 60.0
    ) {
        self.discoverySeconds = discoverySeconds
        self.oauthHTTPSeconds = oauthHTTPSeconds
        self.interactiveConsentSeconds = interactiveConsentSeconds
        self.mcpInitializeSeconds = mcpInitializeSeconds
        self.mcpCallSeconds = mcpCallSeconds
    }

    public static let `default` = T3Timeouts()
}

/// Errors produced by `T3Kit`. All error descriptions are sanitized and never include raw URLs or credentials.
public enum T3Error: Error, LocalizedError, Sendable, Equatable {
    case cliNotFound
    case discoveryFailed(reason: String)
    case discoveryTimedOut
    case invalidEndpoint(reason: String)
    case insecureEndpoint
    case unexpectedRedirect(statusCode: Int)
    case endpointChanged(savedLabel: String, discoveredLabel: String)
    case noSavedConnection
    case authorizationRequired
    case authorizationExpired
    case authorizationDenied(reason: String?)
    case authorizationTimedOut
    case authorizationCancelled
    case oauthMetadataInvalid(reason: String)
    case oauthSecurityViolation(reason: String)
    case oauthRegistrationFailed(statusCode: Int?)
    case oauthStateMismatch
    case oauthIssuerMismatch
    case oauthTokenExchangeFailed(statusCode: Int?)
    case notConnected
    case sessionExpired(reinitialized: Bool)
    case invalidArguments(reason: String)
    case timeout
    case transportFailed(reason: String)
    case httpError(statusCode: Int)
    case malformedResponse(reason: String)
    case rpcError(code: Int, message: String)
    case toolError(toolName: String, message: String)
    case keychainError(status: Int32)

    public var errorDescription: String? {
        switch self {
        case .cliNotFound:
            return "T3 CLI executable could not be located."
        case .discoveryFailed(let reason):
            return "T3 MCP discovery failed: \(T3Sanitizer.sanitizeText(reason, maxLength: 256))"
        case .discoveryTimedOut:
            return "T3 MCP discovery timed out."
        case .invalidEndpoint(let reason):
            return "Invalid T3 MCP endpoint: \(T3Sanitizer.sanitizeText(reason, maxLength: 256))"
        case .insecureEndpoint:
            return "Refused insecure plain HTTP endpoint outside loopback."
        case .unexpectedRedirect(let statusCode):
            return "Rejected unexpected HTTP redirect (status \(statusCode))."
        case .endpointChanged(let savedLabel, let discoveredLabel):
            return "Discovered endpoint (\(savedLabel) -> \(discoveredLabel)) changed; explicit confirmation is required."
        case .noSavedConnection:
            return "No saved T3 connection exists. Use interactive connect after confirming discovery."
        case .authorizationRequired:
            return "Interactive T3 OAuth authorization is required."
        case .authorizationExpired:
            return "T3 authorization has expired. Please reconnect."
        case .authorizationDenied(let reason):
            if let reason, !reason.isEmpty {
                return "T3 authorization was denied: \(T3Sanitizer.sanitizeText(reason, maxLength: 256))"
            }
            return "T3 authorization was denied."
        case .authorizationTimedOut:
            return "Timed out waiting for interactive T3 OAuth consent."
        case .authorizationCancelled:
            return "T3 authorization was cancelled."
        case .oauthMetadataInvalid(let reason):
            return "OAuth server metadata is invalid: \(T3Sanitizer.sanitizeText(reason, maxLength: 256))"
        case .oauthSecurityViolation(let reason):
            return "OAuth security policy rejected server response: \(T3Sanitizer.sanitizeText(reason, maxLength: 256))"
        case .oauthRegistrationFailed(let statusCode):
            if let statusCode {
                return "OAuth dynamic client registration failed (HTTP \(statusCode))."
            }
            return "OAuth dynamic client registration failed."
        case .oauthStateMismatch:
            return "OAuth callback state did not match the initiated authorization request."
        case .oauthIssuerMismatch:
            return "OAuth callback issuer did not match the authorized issuer."
        case .oauthTokenExchangeFailed(let statusCode):
            if let statusCode {
                return "OAuth token exchange failed (HTTP \(statusCode))."
            }
            return "OAuth token exchange failed."
        case .notConnected:
            return "T3 client is not connected."
        case .sessionExpired(let reinitialized):
            if reinitialized {
                return "MCP session expired and was reinitialized; the operation was not automatically retried."
            }
            return "MCP session expired; reconnect is required."
        case .invalidArguments(let reason):
            return "Invalid tool arguments: \(T3Sanitizer.sanitizeText(reason, maxLength: 256))"
        case .timeout:
            return "T3 MCP request timed out."
        case .transportFailed(let reason):
            return "T3 MCP transport failed: \(T3Sanitizer.sanitizeText(reason, maxLength: 256))"
        case .httpError(let statusCode):
            return "T3 MCP server returned HTTP \(statusCode)."
        case .malformedResponse(let reason):
            return "Malformed response from T3 MCP server: \(T3Sanitizer.sanitizeText(reason, maxLength: 256))"
        case .rpcError(let code, let message):
            return "T3 MCP RPC error (\(code)): \(T3Sanitizer.sanitizeText(message, maxLength: 512))"
        case .toolError(let toolName, let message):
            return "T3 tool '\(T3Sanitizer.sanitizeText(toolName, maxLength: 128))' returned an error: \(T3Sanitizer.sanitizeText(message, maxLength: 512))"
        case .keychainError(let status):
            return "Keychain operation failed (OSStatus \(status))."
        }
    }
}

/// Sanitizes strings and JSON payloads returned from untrusted network responses or errors.
internal enum T3Sanitizer {
    static let maxStringLength = 65_536
    static let maxNestingDepth = 32
    static let maxCollectionEntries = 2_048

    /// Removes ANSI escape sequences, strips non-printable control characters (preserving `\n` and `\t`),
    /// scrubs any provided sensitive secrets, and caps string length.
    static func sanitizeText(
        _ input: String,
        maxLength: Int = maxStringLength,
        redacting secrets: [String] = []
    ) -> String {
        var text = stripANSIEscapes(input)
        // Redact longer secrets first so full URLs/paths are replaced before shorter path segments.
        for secret in secrets.sorted(by: { $0.count > $1.count }) where secret.count >= 6 {
            text = text.replacingOccurrences(of: secret, with: "[REDACTED]")
        }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(text.unicodeScalars.count, maxLength))
        var count = 0
        for scalar in text.unicodeScalars {
            if count >= maxLength {
                break
            }
            let v = scalar.value
            // Allow tab (0x09) and newline (0x0A); drop other C0 controls (0x00-0x1F) and DEL/C1 (0x7F-0x9F)
            if v == 0x09 || v == 0x0A || (v >= 0x20 && v != 0x7F && !(v >= 0x80 && v <= 0x9F)) {
                scalars.append(scalar)
                count += 1
            } else if v == 0x0D {
                // Normalize CR away (CRLF becomes LF)
                continue
            }
        }
        return String(scalars)
    }

    /// Recursively sanitizes a JSON-compatible dictionary for safe consumption by callers.
    static func sanitizeDictionary(
        _ dict: [String: Any],
        redacting secrets: [String] = [],
        depth: Int = 0
    ) -> [String: Any] {
        guard depth < maxNestingDepth else {
            return ["_truncated": true]
        }
        var result: [String: Any] = [:]
        var count = 0
        for (rawKey, rawValue) in dict {
            if count >= maxCollectionEntries {
                result["_truncated"] = true
                break
            }
            let key = sanitizeText(rawKey, maxLength: 512, redacting: secrets)
            result[key] = sanitizeValue(rawValue, redacting: secrets, depth: depth + 1)
            count += 1
        }
        return result
    }

    static func sanitizeValue(
        _ value: Any,
        redacting secrets: [String] = [],
        depth: Int = 0
    ) -> Any {
        guard depth < maxNestingDepth else {
            return "[truncated]"
        }
        if let string = value as? String {
            return sanitizeText(string, maxLength: maxStringLength, redacting: secrets)
        }
        if let dict = value as? [String: Any] {
            return sanitizeDictionary(dict, redacting: secrets, depth: depth)
        }
        if let array = value as? [Any] {
            var sanitized: [Any] = []
            sanitized.reserveCapacity(min(array.count, maxCollectionEntries))
            for item in array.prefix(maxCollectionEntries) {
                sanitized.append(sanitizeValue(item, redacting: secrets, depth: depth + 1))
            }
            return sanitized
        }
        if value is NSNull {
            return NSNull()
        }
        if let number = value as? NSNumber {
            return number
        }
        if let bool = value as? Bool {
            return bool
        }
        return sanitizeText(String(describing: value), maxLength: 1024, redacting: secrets)
    }

    private static func stripANSIEscapes(_ input: String) -> String {
        guard input.contains("\u{1B}") else { return input }
        var output = ""
        output.reserveCapacity(input.count)
        let scalars = Array(input.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i].value == 0x1B {
                // CSI: ESC [ ... final byte 0x40-0x7E
                if i + 1 < scalars.count, scalars[i + 1] == "[" {
                    i += 2
                    while i < scalars.count {
                        let v = scalars[i].value
                        i += 1
                        if v >= 0x40 && v <= 0x7E {
                            break
                        }
                    }
                    continue
                }
                // OSC: ESC ] ... BEL or ST (ESC \)
                if i + 1 < scalars.count, scalars[i + 1] == "]" {
                    i += 2
                    while i < scalars.count {
                        if scalars[i].value == 0x07 {
                            i += 1
                            break
                        }
                        if scalars[i].value == 0x1B, i + 1 < scalars.count, scalars[i + 1] == "\\" {
                            i += 2
                            break
                        }
                        i += 1
                    }
                    continue
                }
                i += 1
                continue
            }
            output.unicodeScalars.append(scalars[i])
            i += 1
        }
        return output
    }
}
