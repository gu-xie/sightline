import Foundation
import Security
import XCTest
@testable import T3Kit

final class T3EndpointAndSanitizerTests: XCTestCase {
    func testLoopbackHTTPAndRemoteHTTPSValidation() throws {
        let localIPv4 = try T3EndpointPolicy.validateMCPEndpoint(
            urlString: "http://127.0.0.1:3773/mcp/",
            isT3Connect: false
        )
        XCTAssertEqual(localIPv4.connectionKind, .localLoopback)
        XCTAssertEqual(localIPv4.url.absoluteString, "http://127.0.0.1:3773/mcp")
        XCTAssertEqual(localIPv4.displayLabel, "Local (127.0.0.1:3773)")
        XCTAssertFalse(localIPv4.displayLabel.contains("http://"))
        XCTAssertFalse(localIPv4.displayLabel.contains("/mcp"))

        let localhost = try T3EndpointPolicy.validateMCPEndpoint(
            urlString: "http://LOCALHOST:4000/mcp",
            isT3Connect: false
        )
        XCTAssertEqual(localhost.connectionKind, .localLoopback)
        XCTAssertEqual(localhost.host, "localhost")
        XCTAssertEqual(localhost.displayLabel, "Local (localhost:4000)")

        let ipv6Loopback = try T3EndpointPolicy.validateMCPEndpoint(
            urlString: "http://[::1]:3773/mcp",
            isT3Connect: false
        )
        XCTAssertEqual(ipv6Loopback.connectionKind, .localLoopback)
        XCTAssertTrue(ipv6Loopback.isLoopback)

        let connect = try T3EndpointPolicy.validateMCPEndpoint(
            urlString: "https://env-demo.t3.codes:443/secret-path/mcp",
            isT3Connect: true
        )
        XCTAssertEqual(connect.connectionKind, .t3Connect)
        XCTAssertEqual(connect.url.absoluteString, "https://env-demo.t3.codes/secret-path/mcp")
        XCTAssertEqual(connect.displayLabel, "T3 Connect (env-demo.t3.codes)")
        XCTAssertFalse(connect.displayLabel.contains("secret-path"))
        XCTAssertFalse(connect.displayLabel.contains("https://"))
    }

    func testRejectsInsecureNonLoopbackHTTPAndMalformedEndpoints() {
        let insecureURLs = [
            "http://192.168.1.42:3773/mcp",
            "http://100.64.0.10:3773/mcp",
            "http://env-demo.t3.codes/mcp",
            "http://0.0.0.0:3773/mcp",
        ]
        for url in insecureURLs {
            XCTAssertThrowsError(try T3EndpointPolicy.validateMCPEndpoint(urlString: url, isT3Connect: false)) { error in
                XCTAssertEqual(error as? T3Error, .insecureEndpoint)
                // Error description must never expose the raw URL
                XCTAssertFalse(error.localizedDescription.contains(url))
            }
        }

        // Reject embedded credentials, query strings, fragments, non-HTTP schemes, and T3 Connect on loopback
        let invalidCases: [(String, Bool)] = [
            ("https://user:pass@env.t3.codes/mcp", true),
            ("https://env.t3.codes/mcp?token=secret123", true),
            ("https://env.t3.codes/mcp#frag", true),
            ("file:///tmp/mcp", false),
            ("ws://127.0.0.1:3773/mcp", false),
            ("http://127.0.0.1:3773/mcp", true),
        ]
        for (url, isConnect) in invalidCases {
            XCTAssertThrowsError(try T3EndpointPolicy.validateMCPEndpoint(urlString: url, isT3Connect: isConnect)) { error in
                guard case .invalidEndpoint = error as? T3Error else {
                    XCTFail("Expected invalidEndpoint for \(url), got \(error)")
                    return
                }
                XCTAssertFalse(error.localizedDescription.contains("secret123"))
                XCTAssertFalse(error.localizedDescription.contains("pass"))
            }
        }
    }

    func testOAuthURLBoundariesBlockSSRFAndDowngrades() throws {
        let remoteHTTPS = try T3EndpointPolicy.validateMCPEndpoint(
            urlString: "https://env.t3.codes/mcp",
            isT3Connect: true
        )

        // Remote HTTPS server cannot direct OAuth to loopback (SSRF defense)
        XCTAssertThrowsError(try T3EndpointPolicy.validateOAuthURL(
            "http://127.0.0.1:8080/oauth/token",
            forMCPEndpoint: remoteHTTPS
        )) { error in
            guard case .oauthSecurityViolation = error as? T3Error else {
                XCTFail("Expected oauthSecurityViolation, got \(error)")
                return
            }
        }

        XCTAssertThrowsError(try T3EndpointPolicy.validateOAuthURL(
            "https://127.0.0.1:8443/oauth/token",
            forMCPEndpoint: remoteHTTPS
        )) { error in
            guard case .oauthSecurityViolation = error as? T3Error else {
                XCTFail("Expected oauthSecurityViolation, got \(error)")
                return
            }
        }

        // Cross-origin check when requiredOrigin is pinned
        XCTAssertThrowsError(try T3EndpointPolicy.validateOAuthURL(
            "https://evil.example.com/.well-known/oauth-protected-resource",
            forMCPEndpoint: remoteHTTPS,
            requiredOrigin: remoteHTTPS.origin
        )) { error in
            guard case .oauthSecurityViolation = error as? T3Error else {
                XCTFail("Expected oauthSecurityViolation, got \(error)")
                return
            }
        }

        // Same-origin HTTPS passes
        let valid = try T3EndpointPolicy.validateOAuthURL(
            "https://env.t3.codes/.well-known/oauth-protected-resource",
            forMCPEndpoint: remoteHTTPS,
            requiredOrigin: remoteHTTPS.origin
        )
        XCTAssertEqual(valid.absoluteString, "https://env.t3.codes/.well-known/oauth-protected-resource")
    }

    func testSanitizerStripsANSIControlsAndRedactsSecrets() {
        let raw = "\u{1B}[31mError\u{1B}[0m\u{0007}: leaked tok_super_secret_12345\r\nLine\t2\u{0000}\u{0085}"
        let cleaned = T3Sanitizer.sanitizeText(raw, redacting: ["tok_super_secret_12345"])
        XCTAssertEqual(cleaned, "Error: leaked [REDACTED]\nLine\t2")

        let nested: [String: Any] = [
            "msg": "\u{1B}]0;title\u{0007}ok tok_super_secret_12345",
            "list": ["a\u{0001}b", 42],
        ]
        let sanitized = T3Sanitizer.sanitizeDictionary(nested, redacting: ["tok_super_secret_12345"])
        XCTAssertEqual(sanitized["msg"] as? String, "ok [REDACTED]")
        let list = sanitized["list"] as? [Any]
        XCTAssertEqual(list?.first as? String, "ab")
    }

    func testKeychainQueryAttributesEnforceDeviceOnlyAndNonSynchronizable() {
        let store = KeychainCredentialStore(service: "com.sightline.t3kit.test-only")
        let addQuery = store.addQuery(account: store.accountName(forEndpointKey: "abc123"), data: Data("{}".utf8))

        XCTAssertEqual(addQuery[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(addQuery[kSecAttrService as String] as? String, "com.sightline.t3kit.test-only")
        XCTAssertEqual(addQuery[kSecAttrAccount as String] as? String, "endpoint.abc123")
        XCTAssertEqual(addQuery[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertEqual(addQuery[kSecAttrSynchronizable as String] as? Bool, false)
    }

    func testWWWAuthenticateParser() {
        let header = #"Bearer realm="T3 Code", resource_metadata="https://env.t3.codes/.well-known/oauth-protected-resource/mcp", scope="orchestration:read orchestration:operate""#
        let parsed = T3OAuthClient.parseWWWAuthenticate(header)
        XCTAssertEqual(parsed.resourceMetadataURL, "https://env.t3.codes/.well-known/oauth-protected-resource/mcp")
        XCTAssertEqual(parsed.scope, "orchestration:read orchestration:operate")
        XCTAssertNil(parsed.error)
    }

    func testSSEParserHandlesMultilineCRLFAndComments() throws {
        let stream = ": keepalive\r\n\r\nevent: message\r\nid: 1\r\ndata: {\"jsonrpc\":\"2.0\",\r\ndata: \"id\":7,\"result\":{\"ok\":true}}\r\n\r\n"
        let events = try SSEParser.parse(Data(stream.utf8))
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].event, "message")
        XCTAssertEqual(events[0].id, "1")
        XCTAssertEqual(events[0].data, "{\"jsonrpc\":\"2.0\",\n\"id\":7,\"result\":{\"ok\":true}}")
    }

    func testLoopbackCallbackStrictPathAndDuplicateFieldRejection() {
        // Valid exact callback path
        let valid = T3LoopbackCallbackServer.parseCallbackTarget("/oauth/callback?code=abc123&state=xyz789&iss=http%3A%2F%2F127.0.0.1%3A3773")
        XCTAssertEqual(valid, .callback(OAuthCallbackResult(
            code: "abc123",
            state: "xyz789",
            issuer: "http://127.0.0.1:3773",
            error: nil,
            errorDescription: nil
        )))

        // Incidental browser paths ignored as notCallbackPath
        XCTAssertEqual(T3LoopbackCallbackServer.parseCallbackTarget("/favicon.ico"), .notCallbackPath)

        // Encoded, trailing-slash, or dot-segment paths must NOT match callback path
        XCTAssertEqual(T3LoopbackCallbackServer.parseCallbackTarget("/oauth/%63allback?code=a&state=b"), .notCallbackPath)
        XCTAssertEqual(T3LoopbackCallbackServer.parseCallbackTarget("/oauth/callback/?code=a&state=b"), .notCallbackPath)
        XCTAssertEqual(T3LoopbackCallbackServer.parseCallbackTarget("/foo/../oauth/callback?code=a&state=b"), .notCallbackPath)

        // Authority injection, protocol-relative, or fragment targets rejected as invalidRequest
        for badTarget in [
            "@evil.com/oauth/callback?code=a&state=b",
            "//127.0.0.1/oauth/callback?code=a&state=b",
            "/oauth/callback?code=a&state=b#frag",
            "http://127.0.0.1/oauth/callback?code=a&state=b",
        ] {
            if case .invalidRequest = T3LoopbackCallbackServer.parseCallbackTarget(badTarget) {
                // expected
            } else {
                XCTFail("Expected invalidRequest for \(badTarget)")
            }
        }

        // Duplicate auth parameters and mixed code+error rejected as securityViolation
        for duplicateTarget in [
            "/oauth/callback?code=a&code=b&state=s",
            "/oauth/callback?code=a&state=s1&state=s2",
            "/oauth/callback?code=a&state=s&iss=http://127.0.0.1:1&iss=http://127.0.0.1:2",
            "/oauth/callback?error=access_denied&error=server_error&state=s",
            "/oauth/callback?error=access_denied&error_description=a&error_description=b&state=s",
            "/oauth/callback?code=a&error=access_denied&state=s",
        ] {
            if case .securityViolation = T3LoopbackCallbackServer.parseCallbackTarget(duplicateTarget) {
                // expected
            } else {
                XCTFail("Expected securityViolation for \(duplicateTarget)")
            }
        }
    }

    func testValidateResourceURIAndSSRFExtendedTargets() throws {
        let endpoint = try T3EndpointPolicy.validateMCPEndpoint(
            urlString: "https://env.t3.codes/tenant-secret/mcp",
            isT3Connect: true
        )

        // Exact match, parent path prefix, and origin-level resource are valid
        XCTAssertEqual(
            try T3EndpointPolicy.validateResourceURI("https://env.t3.codes/tenant-secret/mcp", forMCPEndpoint: endpoint),
            "https://env.t3.codes/tenant-secret/mcp"
        )
        XCTAssertEqual(
            try T3EndpointPolicy.validateResourceURI("https://env.t3.codes/tenant-secret", forMCPEndpoint: endpoint),
            "https://env.t3.codes/tenant-secret"
        )
        XCTAssertEqual(
            try T3EndpointPolicy.validateResourceURI("https://env.t3.codes", forMCPEndpoint: endpoint),
            "https://env.t3.codes"
        )

        // Sibling path, partial segment prefix, cross-origin, query, or fragment are rejected
        for badResource in [
            "https://env.t3.codes/other/mcp",
            "https://env.t3.codes/tenant",
            "https://other.t3.codes/tenant-secret/mcp",
            "https://env.t3.codes/tenant-secret/mcp?x=1",
            "https://env.t3.codes/tenant-secret/mcp#frag",
        ] {
            XCTAssertThrowsError(try T3EndpointPolicy.validateResourceURI(badResource, forMCPEndpoint: endpoint))
        }

        // Additional loopback/local SSRF aliases blocked for remote endpoints
        for ssrfTarget in [
            "https://127.0.0.2/oauth/token",
            "https://0.0.0.0/oauth/token",
            "https://sub.localhost/oauth/token",
            "https://[::ffff:127.0.0.1]/oauth/token",
        ] {
            XCTAssertThrowsError(try T3EndpointPolicy.validateOAuthURL(ssrfTarget, forMCPEndpoint: endpoint))
        }
    }
}
