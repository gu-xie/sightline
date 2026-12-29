import CryptoKit
import Foundation

/// Validated, canonical representation of a T3 Code MCP endpoint.
/// The underlying URL stays internal so public surfaces never expose raw paths, queries, or secrets.
internal struct T3Endpoint: Sendable, Equatable {
    let url: URL
    let scheme: String
    let host: String
    let port: Int?
    let path: String
    let connectionKind: T3ConnectionKind
    let endpointKey: String
    let displayLabel: String

    /// Origin string (`scheme://host[:nonDefaultPort]`) used for strict same-origin checks.
    var origin: String {
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        if let port, !T3EndpointPolicy.isDefaultPort(port, forScheme: scheme) {
            return "\(scheme)://\(formattedHost):\(port)"
        }
        return "\(scheme)://\(formattedHost)"
    }

    var isLoopback: Bool {
        T3EndpointPolicy.isLoopbackHost(host)
    }

    var isHTTPS: Bool {
        scheme == "https"
    }

    /// Path substrings that may carry secret capability tokens (e.g. T3 Connect path segments).
    var sensitivePathComponents: [String] {
        guard path != "/" && path != "/mcp" else { return [] }
        let genericSegments: Set<String> = ["mcp", "api", "v1", "v2", "oauth", "rpc"]
        var results: [String] = [path]
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        if !trimmed.isEmpty && trimmed != "mcp" {
            results.append(trimmed)
        }
        for segment in trimmed.split(separator: "/") {
            let value = String(segment)
            if value.count >= 6 && !genericSegments.contains(value.lowercased()) {
                results.append(value)
            }
        }
        return results
    }
}

/// Validates MCP endpoints and OAuth metadata URLs against transport security and host boundaries.
internal enum T3EndpointPolicy {
    static func isLoopbackHost(_ host: String) -> Bool {
        let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return normalized == "127.0.0.1" || normalized == "localhost" || normalized == "::1"
    }

    /// Broader loopback/local-host check used to prevent remote endpoints from steering OAuth requests to local interfaces.
    static func isLoopbackOrLocalTarget(_ host: String) -> Bool {
        let normalized = host.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if isLoopbackHost(normalized) {
            return true
        }
        if normalized.hasSuffix(".localhost") {
            return true
        }
        if normalized == "0.0.0.0" || normalized == "::" || normalized == "0:0:0:0:0:0:0:0" || normalized == "0:0:0:0:0:0:0:1" {
            return true
        }
        if normalized.hasPrefix("127.") || normalized.hasPrefix("::ffff:127.") || normalized.hasPrefix("::ffff:7f") {
            return true
        }
        return false
    }

    static func isDefaultPort(_ port: Int, forScheme scheme: String) -> Bool {
        (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
    }

    /// Validates and canonicalizes a T3 MCP endpoint URL.
    /// Rejects non-loopback HTTP, embedded credentials, query strings, fragments, and unsupported schemes.
    static func validateMCPEndpoint(urlString: String, isT3Connect: Bool) throws -> T3Endpoint {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(),
              let rawHost = components.host, !rawHost.isEmpty
        else {
            throw T3Error.invalidEndpoint(reason: "URL could not be parsed.")
        }

        guard components.user == nil && components.password == nil else {
            throw T3Error.invalidEndpoint(reason: "Endpoint must not contain embedded credentials.")
        }
        guard components.query == nil && components.fragment == nil else {
            throw T3Error.invalidEndpoint(reason: "Endpoint must not contain query parameters or fragments.")
        }

        let host = rawHost.lowercased()
        let loopback = isLoopbackHost(host)

        switch rawScheme {
        case "https":
            break
        case "http":
            guard loopback else {
                throw T3Error.insecureEndpoint
            }
        default:
            throw T3Error.invalidEndpoint(reason: "Unsupported URL scheme.")
        }

        let effectivePort: Int? = components.port.flatMap { port in
            isDefaultPort(port, forScheme: rawScheme) ? nil : port
        }

        let normalizedPath: String
        if components.path.isEmpty {
            normalizedPath = "/"
        } else if components.path.count > 1 && components.path.hasSuffix("/") {
            normalizedPath = String(components.path.dropLast())
        } else {
            normalizedPath = components.path
        }

        var canonical = URLComponents()
        canonical.scheme = rawScheme
        canonical.host = host
        canonical.port = effectivePort
        canonical.path = normalizedPath

        guard let url = canonical.url else {
            throw T3Error.invalidEndpoint(reason: "Failed to canonicalize endpoint URL.")
        }

        let kind: T3ConnectionKind
        if isT3Connect {
            guard rawScheme == "https" && !loopback else {
                throw T3Error.invalidEndpoint(reason: "T3 Connect endpoint must use remote HTTPS.")
            }
            kind = .t3Connect
        } else if loopback {
            kind = .localLoopback
        } else {
            kind = .remoteHTTPS
        }

        let key = sha256Hex(url.absoluteString)
        let label = formatDisplayLabel(host: host, port: effectivePort, kind: kind)

        return T3Endpoint(
            url: url,
            scheme: rawScheme,
            host: host,
            port: effectivePort,
            path: normalizedPath,
            connectionKind: kind,
            endpointKey: key,
            displayLabel: label
        )
    }

    /// Formats a display-safe host/connection label that never exposes scheme, path, query, or tokens.
    static func formatDisplayLabel(host: String, port: Int?, kind: T3ConnectionKind) -> String {
        let safeHost = T3Sanitizer.sanitizeText(host, maxLength: 128)
        let formattedHost = safeHost.contains(":") && !safeHost.hasPrefix("[") ? "[\(safeHost)]" : safeHost
        let hostPort = port.map { "\(formattedHost):\($0)" } ?? formattedHost
        switch kind {
        case .t3Connect:
            return "T3 Connect (\(hostPort))"
        case .localLoopback:
            return "Local (\(hostPort))"
        case .remoteHTTPS:
            return "HTTPS (\(hostPort))"
        }
    }

    /// Extracts canonical origin (`scheme://host[:nonDefaultPort]`) from any valid HTTP(S) URL.
    static func canonicalOrigin(of url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let rawHost = components.host, !rawHost.isEmpty
        else {
            return nil
        }
        let host = rawHost.lowercased()
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        if let port = components.port, !isDefaultPort(port, forScheme: scheme) {
            return "\(scheme)://\(formattedHost):\(port)"
        }
        return "\(scheme)://\(formattedHost)"
    }

    /// Validates an auxiliary OAuth URL (metadata, authorization, token, registration) against security boundaries:
    /// - Rejects embedded userinfo or fragments
    /// - Enforces HTTPS for remote endpoints (no HTTPS -> HTTP downgrade)
    /// - Blocks remote HTTPS servers from directing clients to loopback hosts (SSRF defense)
    /// - Optionally requires exact origin match with `requiredOrigin`
    static func validateOAuthURL(
        _ urlString: String,
        forMCPEndpoint mcpEndpoint: T3Endpoint,
        requiredOrigin: String? = nil,
        allowQuery: Bool = false
    ) throws -> URL {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let rawHost = components.host, !rawHost.isEmpty,
              let url = components.url
        else {
            throw T3Error.oauthSecurityViolation(reason: "Malformed OAuth URL.")
        }

        guard components.user == nil && components.password == nil else {
            throw T3Error.oauthSecurityViolation(reason: "OAuth URL must not include embedded credentials.")
        }
        guard components.fragment == nil else {
            throw T3Error.oauthSecurityViolation(reason: "OAuth URL must not include a fragment.")
        }
        if !allowQuery && components.query != nil {
            throw T3Error.oauthSecurityViolation(reason: "OAuth endpoint URL must not include query parameters.")
        }

        let host = rawHost.lowercased()
        let loopback = isLoopbackHost(host)
        let localTarget = isLoopbackOrLocalTarget(host)

        switch scheme {
        case "https":
            break
        case "http":
            guard loopback else {
                throw T3Error.oauthSecurityViolation(reason: "OAuth URL must use HTTPS outside loopback.")
            }
            guard mcpEndpoint.isLoopback else {
                throw T3Error.oauthSecurityViolation(reason: "Remote MCP endpoint cannot downgrade OAuth to loopback HTTP.")
            }
        default:
            throw T3Error.oauthSecurityViolation(reason: "OAuth URL uses unsupported scheme.")
        }

        if !mcpEndpoint.isLoopback && localTarget {
            throw T3Error.oauthSecurityViolation(reason: "Remote MCP endpoint cannot target loopback OAuth URLs.")
        }

        if mcpEndpoint.isHTTPS && scheme != "https" {
            throw T3Error.oauthSecurityViolation(reason: "HTTPS MCP endpoint requires HTTPS OAuth endpoints.")
        }

        if let requiredOrigin {
            guard let actualOrigin = canonicalOrigin(of: url), actualOrigin == requiredOrigin else {
                throw T3Error.oauthSecurityViolation(reason: "OAuth URL origin does not match expected trusted origin.")
            }
        }

        return url
    }

    /// Validates a Protected Resource Metadata `resource` URI (RFC 9728 / RFC 8707) against the MCP endpoint:
    /// - Same origin, no userinfo/query/fragment, transport security enforced
    /// - Path must match the MCP endpoint path or be a strict path-segment prefix of it
    static func validateResourceURI(
        _ resourceString: String,
        forMCPEndpoint mcpEndpoint: T3Endpoint
    ) throws -> String {
        let trimmed = resourceString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw T3Error.oauthMetadataInvalid(reason: "Protected resource metadata missing 'resource'.")
        }

        let validatedURL = try validateOAuthURL(
            trimmed,
            forMCPEndpoint: mcpEndpoint,
            requiredOrigin: mcpEndpoint.origin,
            allowQuery: false
        )

        let rawPath = URLComponents(url: validatedURL, resolvingAgainstBaseURL: true)?.path ?? ""
        let normalizedResourcePath = normalizePath(rawPath)
        let normalizedEndpointPath = normalizePath(mcpEndpoint.path)

        let pathMatches =
            normalizedResourcePath == "/" ||
            normalizedResourcePath == normalizedEndpointPath ||
            normalizedEndpointPath.hasPrefix(normalizedResourcePath + "/")

        guard pathMatches else {
            throw T3Error.oauthSecurityViolation(reason: "Protected resource metadata 'resource' path does not cover MCP endpoint.")
        }

        return trimmed
    }

    /// Validates that an interactive OAuth redirect URI targets the ephemeral IPv4 loopback callback path exclusively.
    static func validateLoopbackRedirectURI(_ url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.scheme?.lowercased() == "http",
              components.host?.lowercased() == "127.0.0.1",
              let port = components.port, port > 0,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.percentEncodedPath == T3LoopbackCallbackServer.callbackPath
        else {
            throw T3Error.oauthSecurityViolation(reason: "OAuth redirect URI must be an ephemeral 127.0.0.1 callback URL.")
        }
    }

    private static func normalizePath(_ path: String) -> String {
        if path.isEmpty || path == "/" {
            return "/"
        }
        var result = path.hasPrefix("/") ? path : "/" + path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    /// Normalizes an OAuth issuer URL by lowercasing scheme/host, stripping default port and trailing slash.
    static func normalizeIssuer(_ issuerString: String) -> String? {
        let trimmed = issuerString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil
        else {
            return nil
        }

        var normalized = URLComponents()
        normalized.scheme = scheme
        normalized.host = host
        if let port = components.port, !isDefaultPort(port, forScheme: scheme) {
            normalized.port = port
        }
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        normalized.path = path
        return normalized.url?.absoluteString
    }

    static func sha256Hex(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
