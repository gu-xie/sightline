import Foundation

/// Immutable HTTP response wrapper with case-insensitive header lookup.
internal struct T3HTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    init(statusCode: Int, headers: [String: String], body: Data) {
        self.statusCode = statusCode
        var lowered: [String: String] = [:]
        lowered.reserveCapacity(headers.count)
        for (k, v) in headers {
            lowered[k.lowercased()] = v
        }
        self.headers = lowered
        self.body = body
    }

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    var contentType: String? {
        header("content-type")
    }
}

/// Hardened streaming HTTP transport built on an ephemeral `URLSession` that:
/// - Never follows HTTP redirects (blocks arbitrary host redirects and credential leakage)
/// - Disables cookies, disk caches, and shared credential storage
/// - Enforces incremental maximum response body sizes without buffering unbounded payloads
/// - Enforces true wall-clock timeouts and cooperative Swift Task cancellation
/// - Can finish kept-alive `text/event-stream` responses immediately once a matching SSE event arrives
internal final class T3HTTPTransport: @unchecked Sendable {
    static let defaultMaxResponseBytes = 4 * 1024 * 1024

    private let lock = NSLock()
    private var session: URLSession
    private var delegate: StreamingSessionDelegate
    private let maxResponseBytes: Int
    private let timerQueue = DispatchQueue(label: "com.sightline.t3kit.http.timer", qos: .userInitiated)

    init(maxResponseBytes: Int = T3HTTPTransport.defaultMaxResponseBytes) {
        self.maxResponseBytes = maxResponseBytes
        let initialDelegate = StreamingSessionDelegate()
        self.delegate = initialDelegate
        self.session = Self.makeSession(delegate: initialDelegate)
    }

    deinit {
        delegate.cancelAll()
        session.invalidateAndCancel()
    }

    /// Cancels all in-flight HTTP tasks and recreates a clean ephemeral session for future connections.
    func cancelAllAndReset() {
        let (oldSession, oldDelegate): (URLSession, StreamingSessionDelegate) = lock.withLock {
            let prevSession = session
            let prevDelegate = delegate
            let newDelegate = StreamingSessionDelegate()
            delegate = newDelegate
            session = Self.makeSession(delegate: newDelegate)
            return (prevSession, prevDelegate)
        }
        oldDelegate.cancelAll()
        oldSession.invalidateAndCancel()
    }

    func send(
        url: URL,
        method: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval,
        sseStopCondition: (@Sendable (SSEEvent) -> Bool)? = nil
    ) async throws -> T3HTTPResponse {
        if Task.isCancelled {
            throw T3Error.transportFailed(reason: "Request was cancelled.")
        }

        let effectiveTimeout = max(0.05, timeout)
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: effectiveTimeout
        )
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.httpBody = body
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }

        let (currentSession, currentDelegate): (URLSession, StreamingSessionDelegate) = lock.withLock {
            (session, delegate)
        }

        let activeRequest = ActiveHTTPRequest(
            maxResponseBytes: maxResponseBytes,
            sseStopCondition: sseStopCondition
        )
        let dataTask = currentSession.dataTask(with: request)
        let taskID = dataTask.taskIdentifier

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = DispatchSource.makeTimerSource(queue: timerQueue)
                timer.schedule(deadline: .now() + effectiveTimeout)
                timer.setEventHandler { [weak currentDelegate, weak activeRequest] in
                    currentDelegate?.remove(taskID: taskID)
                    activeRequest?.finish(.failure(T3Error.timeout), cancelTask: true)
                }

                currentDelegate.register(taskID: taskID, request: activeRequest)
                let shouldResume = activeRequest.start(
                    continuation: continuation,
                    task: dataTask,
                    timer: timer
                )
                if shouldResume {
                    timer.resume()
                    dataTask.resume()
                } else {
                    currentDelegate.remove(taskID: taskID)
                    timer.cancel()
                    dataTask.cancel()
                }
            }
        } onCancel: {
            currentDelegate.remove(taskID: taskID)
            activeRequest.finish(
                .failure(T3Error.transportFailed(reason: "Request was cancelled.")),
                cancelTask: true
            )
        }
    }

    private static func makeSession(delegate: StreamingSessionDelegate) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }
}

/// Per-request streaming state supporting incremental size limiting, wall-clock timeout, and early SSE completion.
private final class ActiveHTTPRequest: @unchecked Sendable {
    enum AppendAction {
        case continueReading
        case exceededLimit
        case malformed(Error)
        case completeEarly(T3HTTPResponse)
        case ignore
    }

    let maxResponseBytes: Int
    private let sseStopCondition: (@Sendable (SSEEvent) -> Bool)?

    private let lock = NSLock()
    private var continuation: CheckedContinuation<T3HTTPResponse, Error>?
    private var task: URLSessionDataTask?
    private var timer: DispatchSourceTimer?
    private var statusCode: Int?
    private var headers: [String: String] = [:]
    private var body = Data()
    private var sseParser: IncrementalSSEParser?
    private var finished = false

    init(
        maxResponseBytes: Int,
        sseStopCondition: (@Sendable (SSEEvent) -> Bool)?
    ) {
        self.maxResponseBytes = maxResponseBytes
        self.sseStopCondition = sseStopCondition
    }

    /// Attaches the continuation/task/timer. Returns `false` if already cancelled before start.
    func start(
        continuation: CheckedContinuation<T3HTTPResponse, Error>,
        task: URLSessionDataTask,
        timer: DispatchSourceTimer
    ) -> Bool {
        let alreadyFinished = lock.withLock { () -> Bool in
            if finished {
                return true
            }
            self.continuation = continuation
            self.task = task
            self.timer = timer
            return false
        }
        if alreadyFinished {
            continuation.resume(throwing: T3Error.transportFailed(reason: "Request was cancelled."))
            return false
        }
        return true
    }

    func receiveResponse(_ httpResponse: HTTPURLResponse) -> Bool {
        lock.withLock {
            guard !finished else { return false }
            statusCode = httpResponse.statusCode
            var parsedHeaders: [String: String] = [:]
            for (rawKey, rawValue) in httpResponse.allHeaderFields {
                if let key = rawKey as? String {
                    parsedHeaders[key] = "\(rawValue)"
                }
            }
            headers = parsedHeaders
            let contentType = parsedHeaders.first(where: { $0.key.lowercased() == "content-type" })?.value.lowercased() ?? ""
            if sseStopCondition != nil && contentType.contains("text/event-stream") {
                sseParser = IncrementalSSEParser()
            }
            return true
        }
    }

    func appendData(_ chunk: Data) -> AppendAction {
        lock.withLock {
            guard !finished else { return .ignore }
            if body.count + chunk.count > maxResponseBytes {
                return .exceededLimit
            }
            body.append(chunk)

            if sseParser != nil, let stopCondition = sseStopCondition {
                do {
                    let events = try sseParser!.feed(chunk)
                    for event in events where stopCondition(event) {
                        let code = statusCode ?? 200
                        return .completeEarly(T3HTTPResponse(statusCode: code, headers: headers, body: body))
                    }
                } catch {
                    return .malformed(error)
                }
            }
            return .continueReading
        }
    }

    func completeSuccessfully() {
        let response: Result<T3HTTPResponse, Error> = lock.withLock {
            guard let code = statusCode else {
                return .failure(T3Error.malformedResponse(reason: "Non-HTTP response received."))
            }
            return .success(T3HTTPResponse(statusCode: code, headers: headers, body: body))
        }
        finish(response, cancelTask: false)
    }

    func finish(_ result: Result<T3HTTPResponse, Error>, cancelTask: Bool) {
        let (cont, activeTimer, activeTask): (CheckedContinuation<T3HTTPResponse, Error>?, DispatchSourceTimer?, URLSessionDataTask?) = lock.withLock {
            guard !finished else { return (nil, nil, nil) }
            finished = true
            let c = continuation
            continuation = nil
            let t = timer
            timer = nil
            let u = cancelTask ? task : nil
            task = nil
            return (c, t, u)
        }
        activeTimer?.cancel()
        activeTask?.cancel()
        cont?.resume(with: result)
    }
}

/// Streams HTTP data chunks, refuses every HTTP redirect, and enforces incremental size caps.
private final class StreamingSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [Int: ActiveHTTPRequest] = [:]

    func register(taskID: Int, request: ActiveHTTPRequest) {
        lock.withLock {
            requests[taskID] = request
        }
    }

    @discardableResult
    func remove(taskID: Int) -> ActiveHTTPRequest? {
        lock.withLock {
            requests.removeValue(forKey: taskID)
        }
    }

    private func lookup(taskID: Int) -> ActiveHTTPRequest? {
        lock.withLock {
            requests[taskID]
        }
    }

    func cancelAll() {
        let pending = lock.withLock { () -> [ActiveHTTPRequest] in
            let all = Array(requests.values)
            requests.removeAll()
            return all
        }
        for req in pending {
            req.finish(.failure(T3Error.transportFailed(reason: "Request was cancelled.")), cancelTask: true)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let active = lookup(taskID: dataTask.taskIdentifier) else {
            completionHandler(.cancel)
            return
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            remove(taskID: dataTask.taskIdentifier)
            active.finish(.failure(T3Error.malformedResponse(reason: "Non-HTTP response received.")), cancelTask: false)
            completionHandler(.cancel)
            return
        }

        // Reject all 3xx responses immediately without reading body.
        if (300..<400).contains(httpResponse.statusCode) {
            remove(taskID: dataTask.taskIdentifier)
            active.finish(.failure(T3Error.unexpectedRedirect(statusCode: httpResponse.statusCode)), cancelTask: false)
            completionHandler(.cancel)
            return
        }

        // Reject advertised oversized responses before buffering any bytes.
        if httpResponse.expectedContentLength > Int64(active.maxResponseBytes) {
            remove(taskID: dataTask.taskIdentifier)
            active.finish(.failure(T3Error.malformedResponse(reason: "Response body exceeded maximum allowed size.")), cancelTask: false)
            completionHandler(.cancel)
            return
        }

        guard active.receiveResponse(httpResponse) else {
            remove(taskID: dataTask.taskIdentifier)
            completionHandler(.cancel)
            return
        }

        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let active = lookup(taskID: dataTask.taskIdentifier) else {
            dataTask.cancel()
            return
        }

        switch active.appendData(data) {
        case .continueReading, .ignore:
            break
        case .exceededLimit:
            remove(taskID: dataTask.taskIdentifier)
            active.finish(.failure(T3Error.malformedResponse(reason: "Response body exceeded maximum allowed size.")), cancelTask: true)
        case .malformed(let error):
            remove(taskID: dataTask.taskIdentifier)
            active.finish(.failure(error), cancelTask: true)
        case .completeEarly(let response):
            remove(taskID: dataTask.taskIdentifier)
            active.finish(.success(response), cancelTask: true)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let active = remove(taskID: task.taskIdentifier) else {
            return
        }

        if let error {
            if let urlError = error as? URLError {
                if urlError.code == .timedOut {
                    active.finish(.failure(T3Error.timeout), cancelTask: false)
                } else if urlError.code == .cancelled {
                    active.finish(.failure(T3Error.transportFailed(reason: "Request was cancelled.")), cancelTask: false)
                } else {
                    active.finish(.failure(T3Error.transportFailed(reason: "Network error (\(urlError.code.rawValue)).")), cancelTask: false)
                }
            } else if error is CancellationError {
                active.finish(.failure(T3Error.transportFailed(reason: "Request was cancelled.")), cancelTask: false)
            } else {
                active.finish(.failure(T3Error.transportFailed(reason: "Unexpected transport failure.")), cancelTask: false)
            }
            return
        }

        active.completeSuccessfully()
    }
}

/// Parsed Server-Sent Event frame per WHATWG EventSource specification.
internal struct SSEEvent: Sendable, Equatable {
    let event: String?
    let id: String?
    let data: String
}

/// Incremental UTF-8 safe WHATWG EventSource parser supporting `\r\n`, `\n`, `\r`, BOM, comments, and multi-line `data:`.
internal struct IncrementalSSEParser: Sendable {
    private var lineBuffer = Data()
    private var pendingCR = false
    private var checkedBOM = false
    private var bomBuffer = Data()

    private var currentEventType: String?
    private var currentID: String?
    private var dataLines: [String] = []

    mutating func feed(_ chunk: Data) throws -> [SSEEvent] {
        var bytes = chunk
        if !checkedBOM {
            bomBuffer.append(bytes)
            if bomBuffer.count < 3 {
                // Only hold back if bytes so far could still be a UTF-8 BOM (EF BB BF)
                let bomPrefix: [UInt8] = [0xEF, 0xBB, 0xBF]
                let matchesPrefix = zip(bomBuffer, bomPrefix).allSatisfy { $0 == $1 }
                if matchesPrefix {
                    return []
                }
            }
            checkedBOM = true
            if bomBuffer.count >= 3 && bomBuffer[0] == 0xEF && bomBuffer[1] == 0xBB && bomBuffer[2] == 0xBF {
                bytes = Data(bomBuffer.dropFirst(3))
            } else {
                bytes = bomBuffer
            }
            bomBuffer.removeAll(keepingCapacity: false)
        }

        var events: [SSEEvent] = []
        for byte in bytes {
            if pendingCR {
                pendingCR = false
                if byte == 0x0A {
                    // Consume LF completing a CRLF pair
                    continue
                }
            }
            if byte == 0x0D {
                if let event = try processCurrentLine() {
                    events.append(event)
                }
                pendingCR = true
            } else if byte == 0x0A {
                if let event = try processCurrentLine() {
                    events.append(event)
                }
            } else {
                lineBuffer.append(byte)
            }
        }
        return events
    }

    mutating func finish() throws -> [SSEEvent] {
        var events: [SSEEvent] = []
        if !checkedBOM && !bomBuffer.isEmpty {
            let remaining = bomBuffer
            bomBuffer.removeAll(keepingCapacity: false)
            checkedBOM = true
            for byte in remaining {
                if byte == 0x0D || byte == 0x0A {
                    if let event = try processCurrentLine() {
                        events.append(event)
                    }
                } else {
                    lineBuffer.append(byte)
                }
            }
        }
        if !lineBuffer.isEmpty {
            if let event = try processCurrentLine() {
                events.append(event)
            }
        }
        if let finalEvent = flushEvent() {
            events.append(finalEvent)
        }
        return events
    }

    private mutating func processCurrentLine() throws -> SSEEvent? {
        defer { lineBuffer.removeAll(keepingCapacity: true) }
        guard let line = String(data: lineBuffer, encoding: .utf8) else {
            throw T3Error.malformedResponse(reason: "SSE payload is not valid UTF-8.")
        }

        if line.isEmpty {
            return flushEvent()
        }
        if line.hasPrefix(":") {
            // SSE comment / keepalive
            return nil
        }

        let field: Substring
        var value: Substring
        if let colonIndex = line.firstIndex(of: ":") {
            field = line[..<colonIndex]
            let afterColon = line.index(after: colonIndex)
            value = line[afterColon...]
            if value.hasPrefix(" ") {
                value = value.dropFirst()
            }
        } else {
            field = line[...]
            value = ""
        }

        switch field {
        case "data":
            dataLines.append(String(value))
        case "event":
            currentEventType = String(value)
        case "id":
            if !value.contains("\0") {
                currentID = String(value)
            }
        default:
            break
        }
        return nil
    }

    private mutating func flushEvent() -> SSEEvent? {
        defer {
            currentEventType = nil
            dataLines.removeAll(keepingCapacity: true)
        }
        guard !dataLines.isEmpty else {
            return nil
        }
        return SSEEvent(
            event: currentEventType,
            id: currentID,
            data: dataLines.joined(separator: "\n")
        )
    }
}

/// Parses `text/event-stream` payloads supporting `\r\n`, `\n`, `\r`, comments, and multi-line `data:` fields.
internal enum SSEParser {
    static func parse(_ rawData: Data) throws -> [SSEEvent] {
        var parser = IncrementalSSEParser()
        var events = try parser.feed(rawData)
        events.append(contentsOf: try parser.finish())
        return events
    }
}
