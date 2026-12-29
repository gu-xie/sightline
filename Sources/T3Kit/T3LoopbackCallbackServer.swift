import Foundation
import Network

/// Result captured by the ephemeral loopback OAuth callback listener.
internal struct OAuthCallbackResult: Sendable, Equatable {
    let code: String?
    let state: String?
    let issuer: String?
    let error: String?
    let errorDescription: String?
}

/// Ephemeral HTTP callback server bound strictly to IPv4 loopback (`127.0.0.1`) on an OS-assigned port.
/// Alive only for the duration of an explicit interactive OAuth consent flow and torn down immediately afterward.
internal final class T3LoopbackCallbackServer: @unchecked Sendable {
    static let callbackPath = "/oauth/callback"
    private static let maxRequestBytes = 16_384

    private let queue = DispatchQueue(label: "com.sightline.t3kit.oauth.loopback")
    private let lock = NSLock()
    private var listener: NWListener?
    private var activeConnections: [NWConnection] = []
    private var callbackContinuation: CheckedContinuation<OAuthCallbackResult, Error>?
    private var bufferedResult: Result<OAuthCallbackResult, Error>?
    private var timeoutWorkItem: DispatchWorkItem?
    private var isStopped = false

    private(set) var redirectURI: URL?

    init() {}

    deinit {
        stop()
    }

    /// Starts the ephemeral loopback listener on `127.0.0.1:0` and returns the bound `redirect_uri`.
    func start() async throws -> URL {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = false
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            throw T3Error.transportFailed(reason: "Failed to bind ephemeral loopback OAuth listener.")
        }

        let didStore = lock.withLock { () -> Bool in
            guard !isStopped else { return false }
            self.listener = newListener
            return true
        }
        guard didStore else {
            newListener.cancel()
            throw T3Error.authorizationCancelled
        }

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let stateBox = OnceContinuationBox<UInt16>(continuation)

            newListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let boundPort = newListener.port?.rawValue, boundPort > 0 {
                        stateBox.resume(returning: boundPort)
                    } else {
                        stateBox.resume(throwing: T3Error.transportFailed(reason: "Loopback listener did not report a bound port."))
                    }
                case .failed:
                    stateBox.resume(throwing: T3Error.transportFailed(reason: "Loopback OAuth listener failed to start."))
                    self?.finishCallback(.failure(T3Error.transportFailed(reason: "Loopback OAuth listener failed.")))
                case .cancelled:
                    stateBox.resume(throwing: T3Error.authorizationCancelled)
                    self?.finishCallback(.failure(T3Error.authorizationCancelled))
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleIncomingConnection(connection)
            }

            newListener.start(queue: queue)
        }

        guard let uri = URL(string: "http://127.0.0.1:\(port)\(Self.callbackPath)") else {
            stop()
            throw T3Error.transportFailed(reason: "Could not construct loopback redirect URI.")
        }

        lock.withLock {
            self.redirectURI = uri
        }
        return uri
    }

    /// Waits for a single OAuth callback up to `timeout` seconds, then tears down the listener.
    func waitForCallback(timeout: TimeInterval) async throws -> OAuthCallbackResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                registerCallbackContinuation(continuation, timeout: timeout)
            }
        } onCancel: {
            self.finishCallback(.failure(T3Error.authorizationCancelled))
            self.stop()
        }
    }

    private func registerCallbackContinuation(
        _ continuation: CheckedContinuation<OAuthCallbackResult, Error>,
        timeout: TimeInterval
    ) {
        let immediate: Result<OAuthCallbackResult, Error>? = lock.withLock {
            if let buffered = bufferedResult {
                bufferedResult = nil
                return buffered
            }
            if isStopped {
                return .failure(T3Error.authorizationCancelled)
            }
            callbackContinuation = continuation
            let workItem = DispatchWorkItem { [weak self] in
                self?.finishCallback(.failure(T3Error.authorizationTimedOut))
                self?.stop()
            }
            timeoutWorkItem = workItem
            queue.asyncAfter(deadline: .now() + max(0.5, timeout), execute: workItem)
            return nil
        }

        if let immediate {
            continuation.resume(with: immediate)
        }
    }

    /// Immediately stops the listener, closes any open connections, and cancels any pending wait.
    func stop() {
        lock.lock()
        isStopped = true
        let currentListener = listener
        listener = nil
        let connections = activeConnections
        activeConnections.removeAll()
        let timer = timeoutWorkItem
        timeoutWorkItem = nil
        let pending = callbackContinuation
        callbackContinuation = nil
        lock.unlock()

        timer?.cancel()
        currentListener?.stateUpdateHandler = nil
        currentListener?.newConnectionHandler = nil
        currentListener?.cancel()
        for conn in connections {
            conn.cancel()
        }
        pending?.resume(throwing: T3Error.authorizationCancelled)
    }

    private func handleIncomingConnection(_ connection: NWConnection) {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            connection.cancel()
            return
        }
        activeConnections.append(connection)
        lock.unlock()

        connection.start(queue: queue)
        readHTTPRequest(from: connection, buffer: Data())
    }

    private func readHTTPRequest(from connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [weak self] content, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let content {
                accumulated.append(content)
            }

            if accumulated.count > Self.maxRequestBytes {
                self.sendHTTPResponse(
                    on: connection,
                    statusLine: "413 Payload Too Large",
                    body: Self.htmlPage(title: "Request Too Large", message: "The authorization callback request exceeded the maximum size.")
                ) {
                    connection.cancel()
                }
                return
            }

            if let headerEnd = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = accumulated[..<headerEnd.lowerBound]
                self.processRequestHeader(headerData, on: connection)
                return
            }

            if isComplete {
                self.processRequestHeader(accumulated, on: connection)
                return
            }

            self.readHTTPRequest(from: connection, buffer: accumulated)
        }
    }

    private func processRequestHeader(_ headerData: Data, on connection: NWConnection) {
        guard let text = String(data: headerData, encoding: .utf8),
              let firstLine = text.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false).first
        else {
            sendHTTPResponse(
                on: connection,
                statusLine: "400 Bad Request",
                body: Self.htmlPage(title: "Invalid Request", message: "Sightline could not read the callback request.")
            ) {
                connection.cancel()
            }
            return
        }

        let parts = firstLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            sendHTTPResponse(
                on: connection,
                statusLine: "400 Bad Request",
                body: Self.htmlPage(title: "Invalid Request", message: "Malformed HTTP request line.")
            ) {
                connection.cancel()
            }
            return
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        guard method == "GET" else {
            sendHTTPResponse(
                on: connection,
                statusLine: "405 Method Not Allowed",
                body: Self.htmlPage(title: "Method Not Allowed", message: "Only GET callbacks are accepted.")
            ) {
                connection.cancel()
            }
            return
        }

        switch Self.parseCallbackTarget(rawTarget) {
        case .invalidRequest(let reason):
            sendHTTPResponse(
                on: connection,
                statusLine: "400 Bad Request",
                body: Self.htmlPage(title: "Invalid Callback", message: reason)
            ) {
                connection.cancel()
            }
            return

        case .notCallbackPath:
            // Ignore incidental browser requests such as /favicon.ico without terminating the OAuth flow.
            sendHTTPResponse(
                on: connection,
                statusLine: "404 Not Found",
                body: Self.htmlPage(title: "Not Found", message: "Not Found")
            ) {
                connection.cancel()
            }
            return

        case .securityViolation(let reason):
            sendHTTPResponse(
                on: connection,
                statusLine: "400 Bad Request",
                body: Self.htmlPage(title: "Invalid Callback", message: "The authorization callback was rejected.")
            ) { [weak self] in
                connection.cancel()
                self?.finishCallback(.failure(T3Error.oauthSecurityViolation(reason: reason)))
            }
            return

        case .callback(let result):
            let successHTML: String
            if result.error != nil {
                successHTML = Self.htmlPage(
                    title: "Authorization Did Not Complete",
                    message: "T3 Code authorization did not complete. You can close this tab and return to Sightline."
                )
            } else {
                successHTML = Self.htmlPage(
                    title: "Authorization Received",
                    message: "You can close this tab and return to Sightline."
                )
            }

            sendHTTPResponse(on: connection, statusLine: "200 OK", body: successHTML) { [weak self] in
                connection.cancel()
                self?.finishCallback(.success(result))
            }
        }
    }

    internal enum CallbackTargetParseResult: Equatable {
        case notCallbackPath
        case invalidRequest(reason: String)
        case securityViolation(reason: String)
        case callback(OAuthCallbackResult)
    }

    /// Parses an HTTP origin-form request target strictly:
    /// - Rejects non-origin-form targets, authority injections (`@`, `//`), fragments (`#`), and encoded/non-exact paths
    /// - Returns `.notCallbackPath` for incidental browser paths such as `/favicon.ico`
    /// - Rejects duplicate OAuth callback authorization fields and mixed `code` + `error` responses
    internal static func parseCallbackTarget(_ rawTarget: String) -> CallbackTargetParseResult {
        guard rawTarget.hasPrefix("/"),
              !rawTarget.hasPrefix("//"),
              !rawTarget.contains("#"),
              !rawTarget.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F })
        else {
            return .invalidRequest(reason: "Malformed callback URL.")
        }

        let rawPath: String
        let rawQuery: String?
        if let questionIdx = rawTarget.firstIndex(of: "?") {
            rawPath = String(rawTarget[..<questionIdx])
            rawQuery = String(rawTarget[rawTarget.index(after: questionIdx)...])
        } else {
            rawPath = rawTarget
            rawQuery = nil
        }

        // Strict verbatim path match prevents percent-encoding and dot-segment traversal bypasses.
        guard rawPath == Self.callbackPath else {
            return .notCallbackPath
        }

        var params: [String: String] = [:]
        if let rawQuery, !rawQuery.isEmpty {
            var queryComponents = URLComponents()
            queryComponents.percentEncodedQuery = rawQuery
            guard let items = queryComponents.queryItems else {
                return .invalidRequest(reason: "Malformed callback query string.")
            }

            let authFields: Set<String> = ["code", "state", "iss", "error", "error_description"]
            var seenAuthFields = Set<String>()
            for item in items {
                if authFields.contains(item.name) {
                    guard seenAuthFields.insert(item.name).inserted else {
                        return .securityViolation(reason: "OAuth callback contained duplicate authorization parameters.")
                    }
                    params[item.name] = item.value ?? ""
                }
            }
        }

        if params["code"] != nil && params["error"] != nil {
            return .securityViolation(reason: "OAuth callback contained both code and error parameters.")
        }

        return .callback(OAuthCallbackResult(
            code: params["code"],
            state: params["state"],
            issuer: params["iss"],
            error: params["error"],
            errorDescription: params["error_description"]
        ))
    }

    private func sendHTTPResponse(
        on connection: NWConnection,
        statusLine: String,
        body: String,
        completion: @escaping () -> Void
    ) {
        let bodyData = Data(body.utf8)
        let response = [
            "HTTP/1.1 \(statusLine)",
            "Content-Type: text/html; charset=utf-8",
            "Content-Length: \(bodyData.count)",
            "Cache-Control: no-store",
            "Pragma: no-cache",
            "Referrer-Policy: no-referrer",
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'",
            "X-Content-Type-Options: nosniff",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")

        var payload = Data(response.utf8)
        payload.append(bodyData)

        connection.send(content: payload, completion: .contentProcessed { _ in
            completion()
        })
    }

    private func finishCallback(_ result: Result<OAuthCallbackResult, Error>) {
        lock.lock()
        let timer = timeoutWorkItem
        timeoutWorkItem = nil
        if let continuation = callbackContinuation {
            callbackContinuation = nil
            lock.unlock()
            timer?.cancel()
            continuation.resume(with: result)
        } else if bufferedResult == nil {
            bufferedResult = result
            lock.unlock()
            timer?.cancel()
        } else {
            lock.unlock()
            timer?.cancel()
        }
    }

    private static func htmlPage(title: String, message: String) -> String {
        """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <title>\(title)</title>
        <style>
        body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; padding: 48px 24px; max-width: 480px; margin: 0 auto; color: #1c1c1e; }
        h1 { font-size: 20px; margin-bottom: 12px; }
        p { font-size: 14px; line-height: 1.5; color: #48484a; }
        </style>
        </head>
        <body>
        <h1>\(title)</h1>
        <p>\(message)</p>
        </body>
        </html>
        """
    }
}

private final class OnceContinuationBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        let cont = lock.withLock { () -> CheckedContinuation<T, Error>? in
            let current = continuation
            continuation = nil
            return current
        }
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        let cont = lock.withLock { () -> CheckedContinuation<T, Error>? in
            let current = continuation
            continuation = nil
            return current
        }
        cont?.resume(throwing: error)
    }
}
