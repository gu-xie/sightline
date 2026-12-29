import Foundation
import Network

/// Recorded HTTP request received by ``SyntheticHTTPServer``.
struct RecordedHTTPRequest: Sendable {
    let method: String
    let path: String
    let queryItems: [String: String]
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    func jsonBody() -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    }

    func formBody() -> [String: String] {
        guard let str = String(data: body, encoding: .utf8) else { return [:] }
        var components = URLComponents()
        components.percentEncodedQuery = str
        var dict: [String: String] = [:]
        for item in components.queryItems ?? [] {
            dict[item.name] = item.value ?? ""
        }
        return dict
    }
}

/// Synthetic HTTP response produced by a test route handler.
struct SyntheticHTTPResponse: Sendable {
    let statusCode: Int
    let reasonPhrase: String
    let headers: [String: String]
    let body: Data
    let delaySeconds: TimeInterval
    let streamWriter: (@Sendable (NWConnection, DispatchQueue) -> Void)?

    init(
        statusCode: Int = 200,
        reasonPhrase: String? = nil,
        headers: [String: String] = [:],
        body: Data = Data(),
        delaySeconds: TimeInterval = 0,
        streamWriter: (@Sendable (NWConnection, DispatchQueue) -> Void)? = nil
    ) {
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase ?? Self.defaultReason(for: statusCode)
        self.headers = headers
        self.body = body
        self.delaySeconds = delaySeconds
        self.streamWriter = streamWriter
    }

    static func stream(_ writer: @escaping @Sendable (NWConnection, DispatchQueue) -> Void) -> SyntheticHTTPResponse {
        SyntheticHTTPResponse(statusCode: 200, headers: [:], body: Data(), delaySeconds: 0, streamWriter: writer)
    }

    static func json(_ object: Any, statusCode: Int = 200, headers: [String: String] = [:], delaySeconds: TimeInterval = 0) -> SyntheticHTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        var merged = headers
        merged["Content-Type"] = "application/json"
        return SyntheticHTTPResponse(statusCode: statusCode, headers: merged, body: data, delaySeconds: delaySeconds)
    }

    static func sse(_ streamText: String, statusCode: Int = 200, headers: [String: String] = [:], delaySeconds: TimeInterval = 0) -> SyntheticHTTPResponse {
        var merged = headers
        merged["Content-Type"] = "text/event-stream; charset=utf-8"
        return SyntheticHTTPResponse(statusCode: statusCode, headers: merged, body: Data(streamText.utf8), delaySeconds: delaySeconds)
    }

    static func redirect(to location: String, statusCode: Int = 302) -> SyntheticHTTPResponse {
        SyntheticHTTPResponse(statusCode: statusCode, headers: ["Location": location], body: Data())
    }

    private static func defaultReason(for code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 201: return "Created"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 307: return "Temporary Redirect"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 500: return "Internal Server Error"
        default: return "Status"
        }
    }
}

/// Real TCP HTTP/1.1 test server bound exclusively to `127.0.0.1` on an ephemeral port.
final class SyntheticHTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (RecordedHTTPRequest) -> SyntheticHTTPResponse

    private let queue = DispatchQueue(label: "com.sightline.t3kit.tests.http")
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var handler: Handler
    private var recorded: [RecordedHTTPRequest] = []

    private(set) var port: UInt16 = 0

    var origin: String {
        "http://127.0.0.1:\(port)"
    }

    var mcpURLString: String {
        "\(origin)/mcp"
    }

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func setHandler(_ newHandler: @escaping Handler) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    func recordedRequests() -> [RecordedHTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func start() async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let readyBox = ServerReadyBox(continuation)

            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    readyBox.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    readyBox.resume(throwing: error)
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            listener.start(queue: queue)
        }
        self.port = boundPort
    }

    func stop() {
        lock.lock()
        let current = listener
        listener = nil
        let conns = connections
        connections.removeAll()
        lock.unlock()

        current?.cancel()
        for conn in conns {
            conn.cancel()
        }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()

        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }

            if let parsed = Self.tryParseHTTPRequest(accumulated) {
                self.dispatch(parsed, on: connection)
                return
            }

            if isComplete {
                connection.cancel()
                return
            }
            self.receiveRequest(on: connection, buffer: accumulated)
        }
    }

    private func dispatch(_ request: RecordedHTTPRequest, on connection: NWConnection) {
        lock.lock()
        recorded.append(request)
        let currentHandler = handler
        lock.unlock()

        let response = currentHandler(request)
        if let streamWriter = response.streamWriter {
            let runWriter = {
                streamWriter(connection, self.queue)
            }
            if response.delaySeconds > 0 {
                queue.asyncAfter(deadline: .now() + response.delaySeconds, execute: runWriter)
            } else {
                runWriter()
            }
            return
        }

        let sendBlock = {
            var headerLines = ["HTTP/1.1 \(response.statusCode) \(response.reasonPhrase)"]
            var hasContentLength = false
            for (k, v) in response.headers {
                if k.lowercased() == "content-length" { hasContentLength = true }
                headerLines.append("\(k): \(v)")
            }
            if !hasContentLength {
                headerLines.append("Content-Length: \(response.body.count)")
            }
            headerLines.append("Connection: close")
            headerLines.append("")
            headerLines.append("")

            var payload = Data(headerLines.joined(separator: "\r\n").utf8)
            payload.append(response.body)

            connection.send(content: payload, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }

        if response.delaySeconds > 0 {
            queue.asyncAfter(deadline: .now() + response.delaySeconds, execute: sendBlock)
        } else {
            sendBlock()
        }
    }

    private static func tryParseHTTPRequest(_ data: Data) -> RecordedHTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let sepRange = data.range(of: separator) else {
            return nil
        }

        let headerData = data[..<sepRange.lowerBound]
        let bodyStart = sepRange.upperBound

        guard let headerString = String(data: headerData, encoding: .utf8) else {
            return nil
        }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return nil
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            return nil
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let expectedLength = Int(headers["content-length"] ?? "0") ?? 0
        let availableBody = data[bodyStart...]
        guard availableBody.count >= expectedLength else {
            return nil
        }

        let body = Data(availableBody.prefix(expectedLength))
        let components = URLComponents(string: "http://127.0.0.1" + rawTarget)
        let path = components?.path ?? rawTarget
        var queryItems: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            queryItems[item.name] = item.value ?? ""
        }

        return RecordedHTTPRequest(
            method: method,
            path: path,
            queryItems: queryItems,
            headers: headers,
            body: body
        )
    }
}

private final class ServerReadyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func resume(returning port: UInt16) {
        let cont = lock.withLock { () -> CheckedContinuation<UInt16, Error>? in
            let current = continuation
            continuation = nil
            return current
        }
        cont?.resume(returning: port)
    }

    func resume(throwing error: Error) {
        let cont = lock.withLock { () -> CheckedContinuation<UInt16, Error>? in
            let current = continuation
            continuation = nil
            return current
        }
        cont?.resume(throwing: error)
    }
}
