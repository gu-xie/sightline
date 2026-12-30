import Darwin
import Foundation
import LiveTransport
import MediaKit
import SightlineCore
import XCTest
@testable import Sightline

// MARK: - Loopback-Only OpenAI URLProtocol Stub

/// Intercepts every request issued by the real `OpenAIClient` and forwards ONLY
/// `https://api.openai.com/v1/*` requests to the local loopback mock server on `127.0.0.1`.
/// Any non-matching host or scheme fails immediately so no request ever leaves loopback.
private final class LoopbackOpenAIURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var targetPort: Int = 0
    private static var recordedPaths: [String] = []
    private static var rejectedHosts: [String] = []

    private static let loopbackSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        return URLSession(configuration: cfg)
    }()

    private var activeTask: URLSessionDataTask?

    static func configure(port: Int) {
        lock.lock()
        targetPort = port
        recordedPaths = []
        rejectedHosts = []
        lock.unlock()
    }

    static func snapshot() -> (paths: [String], rejectedHosts: [String]) {
        lock.lock()
        defer { lock.unlock() }
        return (recordedPaths, rejectedHosts)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              url.scheme == "https",
              url.host == "api.openai.com",
              url.path.hasPrefix("/v1/") else {
            let badHost = request.url?.absoluteString ?? "<nil>"
            Self.lock.lock()
            Self.rejectedHosts.append(badHost)
            Self.lock.unlock()
            client?.urlProtocol(
                self,
                didFailWithError: NSError(
                    domain: "SightlineLoopbackTests",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Blocked non-OpenAI URL: \(badHost)"]
                )
            )
            return
        }

        Self.lock.lock()
        let port = Self.targetPort
        Self.recordedPaths.append(url.path)
        Self.lock.unlock()

        guard port > 0,
              var components = URLComponents(string: "http://127.0.0.1:\(port)") else {
            client?.urlProtocol(
                self,
                didFailWithError: NSError(
                    domain: "SightlineLoopbackTests",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Mock loopback server port not configured"]
                )
            )
            return
        }
        components.path = url.path
        components.query = url.query

        guard let targetURL = components.url, targetURL.host == "127.0.0.1" else {
            client?.urlProtocol(
                self,
                didFailWithError: NSError(
                    domain: "SightlineLoopbackTests",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to build 127.0.0.1 loopback URL"]
                )
            )
            return
        }

        var forwarded = URLRequest(url: targetURL)
        forwarded.httpMethod = request.httpMethod ?? "POST"
        forwarded.timeoutInterval = request.timeoutInterval
        if let headers = request.allHTTPHeaderFields {
            for (k, v) in headers where k.lowercased() != "host" {
                forwarded.setValue(v, forHTTPHeaderField: k)
            }
        }
        forwarded.httpBody = Self.extractBody(from: request)

        let task = Self.loopbackSession.dataTask(with: forwarded) { [weak self] data, response, error in
            guard let self else { return }
            if let error {
                self.client?.urlProtocol(self, didFailWithError: error)
                return
            }
            if let http = response as? HTTPURLResponse,
               let rewritten = HTTPURLResponse(
                   url: url,
                   statusCode: http.statusCode,
                   httpVersion: "HTTP/1.1",
                   headerFields: http.allHeaderFields as? [String: String]
               ) {
                self.client?.urlProtocol(self, didReceive: rewritten, cacheStoragePolicy: .notAllowed)
            } else if let response {
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            if let data {
                self.client?.urlProtocol(self, didLoad: data)
            }
            self.client?.urlProtocolDidFinishLoading(self)
        }
        activeTask = task
        task.resume()
    }

    override func stopLoading() {
        activeTask?.cancel()
        activeTask = nil
    }

    private static func extractBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 {
                data.append(buffer, count: count)
            } else {
                break
            }
        }
        return data
    }
}

// MARK: - Simulated Audio & Screen Devices (Permission-Free)

@MainActor
private final class SimulatedAudioDevice: AudioDevice {
    var silent = false
    var onPCM: ((Data) -> Void)?
    var onFailure: ((String) -> Void)?

    private(set) var running = false
    private(set) var startHistory: [Bool] = []
    private(set) var playedBytes = 0
    private(set) var playedBytesSinceReset = 0
    private(set) var playedNonZeroChunks = 0
    private(set) var flushCount = 0

    private var producer: Task<Void, Never>?
    private let toneChunk: Data

    init() {
        // 300 samples (12.5 ms @ 24kHz) of a 440 Hz sine wave, amp 10,000.
        // Arbitrary chunk size exercises bridge.py's 20ms audio framing + Opus encoding.
        let samples = 300
        var pcm = Data(capacity: samples * 2)
        for i in 0..<samples {
            let v = Int16(10_000.0 * sin(2.0 * Double.pi * 440.0 * Double(i) / 24_000.0))
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }
        self.toneChunk = pcm
    }

    func start(voiceProcessing: Bool) throws {
        stop()
        running = true
        startHistory.append(voiceProcessing)
        producer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.running else { return }
                self.onPCM?(self.silent ? Data(count: self.toneChunk.count) : self.toneChunk)
                try? await Task.sleep(for: .milliseconds(12))
            }
        }
    }

    // Deliberately keep producing samples in the simulated device, even while
    // muted. This also verifies the independent gates in Swift and the RTC peer.
    func setInputMuted(_ muted: Bool) {}
    func finishInput() -> Data { Data() }

    func play(_ pcm: Data) {
        playedBytes += pcm.count
        playedBytesSinceReset += pcm.count
        let peak = pcm.withUnsafeBytes { raw -> Int in
            stride(from: 0, to: max(0, raw.count - 1), by: 2).reduce(0) { best, off in
                max(best, abs(Int(raw.loadUnaligned(fromByteOffset: off, as: Int16.self))))
            }
        }
        if peak > 350 {
            playedNonZeroChunks += 1
        }
    }

    func resetPlaybackCounter() {
        playedBytesSinceReset = 0
    }

    func flushPlayback() {
        flushCount += 1
    }

    func stop() {
        producer?.cancel()
        producer = nil
        running = false
    }
}

@MainActor
private final class SimulatedScreenDevice: ScreenDevice {
    var onFrame: ((Data, Int, Int) -> Void)?
    var onFailure: ((String) -> Void)?

    private(set) var running = false
    private(set) var startedWindows: [CaptureWindow] = []
    private(set) var stopCount = 0
    var nextLuma: UInt8 = 40

    static func makeNV12(width: Int, height: Int, y: UInt8, u: UInt8 = 128, v: UInt8 = 128) -> Data {
        var data = Data(capacity: width * height * 3 / 2)
        data.append(contentsOf: repeatElement(y, count: width * height))
        let uvPairs = (width * height) / 4
        for _ in 0..<uvPairs {
            data.append(u)
            data.append(v)
        }
        return data
    }

    func start(window: CaptureWindow, fps: Double) async throws {
        running = true
        startedWindows.append(window)
        emitFrame(y: nextLuma)
    }

    func emitFrame(y: UInt8, width: Int = 320, height: Int = 240) {
        guard running else { return }
        onFrame?(Self.makeNV12(width: width, height: height, y: y), width, height)
    }

    func stop() {
        if running { stopCount += 1 }
        running = false
    }
}

// MARK: - Loopback Mock OpenAI Server Subprocess Handle

private final class LiveServerHandle {
    let port: Int
    private let process: Process
    private let stdinPipe: Pipe
    private let session: URLSession

    init(python: URL, script: URL, apiKey: String, transcript: String,
         waitForInput: Bool = false, rejectLive: String? = nil) throws {
        let stdinP = Pipe()
        let stdoutP = Pipe()
        let stderrP = Pipe()

        let proc = Process()
        proc.executableURL = python
        proc.arguments = [
            "-s", "-E", "-B", "-u", script.path,
            "--api-key", apiKey,
            "--transcript", transcript,
        ] + (waitForInput ? ["--wait-for-input"] : []) + (rejectLive.map { ["--reject-live", $0] } ?? [])
        proc.environment = [
            "PATH": "/usr/bin:/bin",
            "LANG": "C.UTF-8",
            "LC_ALL": "C.UTF-8",
            "PYTHONDONTWRITEBYTECODE": "1",
            "PYTHONNOUSERSITE": "1",
            "PYTHONUNBUFFERED": "1",
        ]
        proc.standardInput = stdinP
        proc.standardOutput = stdoutP
        proc.standardError = stderrP

        try proc.run()
        try? stdinP.fileHandleForReading.close()
        try? stdoutP.fileHandleForWriting.close()
        try? stderrP.fileHandleForWriting.close()

        // Read the single readiness JSON line from stdout with a bounded timeout.
        let outFD = stdoutP.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(10.0)
        var lineBytes = Data()
        while Date() < deadline {
            var pfd = pollfd(fd: outFD, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 100)
            if rc > 0 {
                var byte: UInt8 = 0
                let n = Darwin.read(outFD, &byte, 1)
                if n == 1 {
                    if byte == 0x0A { break }
                    lineBytes.append(byte)
                } else {
                    break
                }
            } else if !proc.isRunning {
                break
            }
        }

        try? stdoutP.fileHandleForReading.close()

        guard let obj = try? JSONSerialization.jsonObject(with: lineBytes) as? JSONObject,
              let host = obj["host"] as? String, host == "127.0.0.1",
              let port = obj["port"] as? Int, port > 0 else {
            proc.terminate()
            proc.waitUntilExit()
            let errData = stderrP.fileHandleForReading.readDataToEndOfFile()
            try? stderrP.fileHandleForReading.close()
            let errText = String(data: errData, encoding: .utf8) ?? ""
            throw NSError(
                domain: "SightlineLoopbackTests",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "live_server.py failed to start: \(errText)"]
            )
        }
        try? stderrP.fileHandleForReading.close()

        self.port = port
        self.process = proc
        self.stdinPipe = stdinP

        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.timeoutIntervalForRequest = 10
        self.session = URLSession(configuration: cfg)
    }

    func fetchState() async throws -> JSONObject {
        let url = URL(string: "http://127.0.0.1:\(port)/_test/state")!
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? JSONObject else {
            throw NSError(domain: "SightlineLoopbackTests", code: 11)
        }
        return obj
    }

    func emit(_ event: JSONObject) async throws {
        try await postControl("/_test/emit", body: event)
    }

    func emit(_ events: [JSONObject]) async throws {
        let url = URL(string: "http://127.0.0.1:\(port)/_test/emit")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: events)
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw NSError(domain: "SightlineLoopbackTests", code: 12)
        }
    }

    func resetAudioCounter() async throws {
        try await postControl("/_test/reset_audio_counter", body: [:])
    }

    private func postControl(_ path: String, body: JSONObject) async throws {
        let url = URL(string: "http://127.0.0.1:\(port)\(path)")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw NSError(domain: "SightlineLoopbackTests", code: 13)
        }
    }

    func stop() {
        let pid = process.processIdentifier
        try? stdinPipe.fileHandleForWriting.close()
        session.invalidateAndCancel()
        let deadline = Date().addingTimeInterval(2.0)
        while process.isRunning && Date() < deadline {
            usleep(20_000)
        }
        if process.isRunning {
            Darwin.kill(pid, SIGKILL)
        }
        process.waitUntilExit()
    }
}

// MARK: - End-to-End Loopback Tests

@MainActor
final class LoopbackTests: XCTestCase {
    private var tempDir: URL!
    private var server: LiveServerHandle?

    private static let testAPIKey = "sk-loopback-test-key"
    private static let expectedTranscript = "Check the trail map elevation units."

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sightline-loopback-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        LoopbackOpenAIURLProtocol.configure(port: 0)
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
        }
        try super.tearDownWithError()
    }

    // MARK: - Paths & Test-Only Loopback Bridge Wrapper

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SightlineTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    private var checkoutVenvPython: URL {
        repoRoot.appendingPathComponent("Transport/.venv/bin/python")
    }

    private var liveServerScript: URL {
        repoRoot.appendingPathComponent("Transport/tests/live_server.py")
    }

    private func resolveServerPython(fallback: URL) -> URL {
        if FileManager.default.isExecutableFile(atPath: checkoutVenvPython.path) {
            return checkoutVenvPython
        }
        return fallback
    }

    private func resolveBridgePaths() throws -> (python: URL, script: URL, bundleRoot: URL?) {
        let env = ProcessInfo.processInfo.environment
        if let rawBundle = env["SIGHTLINE_TEST_BUNDLE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawBundle.isEmpty {
            let bundle = URL(fileURLWithPath: rawBundle)
            let python = bundle.appendingPathComponent("Contents/Resources/Python/bin/python3.12")
            let script = bundle.appendingPathComponent("Contents/Resources/Transport/bridge.py")
            XCTAssertTrue(
                FileManager.default.isExecutableFile(atPath: python.path),
                "Bundle Python missing or non-executable at \(python.path)"
            )
            XCTAssertTrue(
                FileManager.default.isReadableFile(atPath: script.path),
                "Bundle bridge.py missing at \(script.path)"
            )
            return (python, script, bundle)
        }
        let python = checkoutVenvPython
        let script = repoRoot.appendingPathComponent("Transport/bridge.py")
        XCTAssertTrue(
            FileManager.default.isExecutableFile(atPath: python.path),
            "Checkout venv Python missing at \(python.path)"
        )
        XCTAssertTrue(
            FileManager.default.isReadableFile(atPath: script.path),
            "Checkout bridge.py missing at \(script.path)"
        )
        return (python, script, nil)
    }

    /// Creates a test-only Python launcher inside `tempDir` so production `LiveBridge`
    /// (which sends an empty OFFER payload) constrains the real `bridge.py` to loopback ICE
    /// (`{"loopback_only": true}`) and records runtime metadata for assertions.
    private func makeLoopbackBridgeWrapper(
        targetBridge: URL,
        metaOutput: URL
    ) throws -> URL {
        let configURL = tempDir.appendingPathComponent("wrapper_config.json")
        let configData = try JSONSerialization.data(
            withJSONObject: [
                "bridge_path": targetBridge.path,
                "meta_path": metaOutput.path,
            ]
        )
        try configData.write(to: configURL)

        let wrapperCode = """
        import json
        import os
        import pathlib
        import sys

        cfg_path = pathlib.Path(__file__).with_name("wrapper_config.json")
        cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
        bridge_path = pathlib.Path(cfg["bridge_path"]).resolve()
        meta_path = pathlib.Path(cfg["meta_path"])

        sys.path[0] = str(bridge_path.parent)
        import av
        import aiortc
        import bridge

        _orig_handle_offer = bridge.WebRTCBridge._handle_offer

        async def _loopback_handle_offer(self, payload: bytes) -> None:
            if not payload:
                payload = json.dumps({"loopback_only": True}).encode("utf-8")
            return await _orig_handle_offer(self, payload)

        bridge.WebRTCBridge._handle_offer = _loopback_handle_offer

        meta = {
            "pid": os.getpid(),
            "executable": sys.executable,
            "prefix": sys.prefix,
            "bridge_file": str(pathlib.Path(bridge.__file__).resolve()),
            "av_file": str(pathlib.Path(av.__file__).resolve()),
            "aiortc_file": str(pathlib.Path(aiortc.__file__).resolve()),
        }
        meta_path.write_text(json.dumps(meta), encoding="utf-8")
        raise SystemExit(bridge.main())
        """
        let wrapperURL = tempDir.appendingPathComponent("loopback_bridge_wrapper.py")
        try wrapperCode.write(to: wrapperURL, atomically: true, encoding: .utf8)
        return wrapperURL
    }

    private func makeLoopbackOpenAIClient(port: Int) -> OpenAIClient {
        LoopbackOpenAIURLProtocol.configure(port: port)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [LoopbackOpenAIURLProtocol.self]
        return OpenAIClient(configuration: cfg)
    }

    private func waitUntil(
        timeout: TimeInterval = 8.0,
        pollMs: UInt64 = 25,
        _ description: String = "condition",
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() {
                return
            }
            try await Task.sleep(nanoseconds: pollMs * 1_000_000)
        }
        let finalResult = try await condition()
        XCTAssertTrue(finalResult, "Timed out waiting for \(description)", file: file, line: line)
    }

    // MARK: - Complete End-to-End Loopback Test

    func testSolCorrectsOnlyRejectedTimingBeforeConnecting() async throws {
        try await exerciseSolRejection("timing")
    }

    func testSolWithoutT3RequiresExplicitChoiceAfterToolRejection() async throws {
        try await exerciseSolRejection("tools")
    }

    func testUnknownSolRejectionStopsWithoutRetryOrCharge() async throws {
        try await exerciseSolRejection("unknown")
    }

    private func exerciseSolRejection(_ mode: String) async throws {
        let paths = try resolveBridgePaths()
        let wrapper = try makeLoopbackBridgeWrapper(
            targetBridge: paths.script, metaOutput: tempDir.appendingPathComponent("sol.json"))
        let srv = try LiveServerHandle(python: resolveServerPython(fallback: paths.python),
                                       script: liveServerScript, apiKey: Self.testAPIKey,
                                       transcript: Self.expectedTranscript, waitForInput: true, rejectLive: mode)
        self.server = srv
        let mic = SimulatedAudioDevice()
        let runtime = Runtime(offline: true, microphone: mic, screen: SimulatedScreenDevice(),
                              api: makeLoopbackOpenAIClient(port: srv.port), threads: SampleThreads(),
                              windows: { [] }, makeBridge: { LiveBridge(python: paths.python, script: wrapper) },
                              readKey: { Self.testAPIKey })
        let ledger = try Ledger()
        let app = Coordinator(runtime: runtime, ledger: ledger)
        defer { app.shutDown() }
        app.preferences.project = ""
        app.preferences.router = .sol
        app.preferences.readySound = false
        await app.prepare()
        XCTAssertEqual(app.hub.projectName, "Scratch")
        XCTAssertFalse(app.hub.tools.isEmpty)
        var keys = GestureMachine()
        XCTAssertNil(keys.feed(.down(.control), at: 1))
        app.handle(try XCTUnwrap(keys.feed(.up(.control), at: 1.1)))
        if mode != "timing" {
            try await waitUntil(timeout: 8, "Sol HTTP 400") { app.state.live == .off && app.requestProblem != nil }
            let problem = try XCTUnwrap(app.requestProblem)
            XCTAssertTrue(app.issue?.contains("Sol") == true)
            XCTAssertTrue(app.issue?.contains("HTTP 400") == true)
            XCTAssertEqual(app.status, "Needs attention")
            XCTAssertTrue(problem.details.contains("gpt-6.2-sol"))
            XCTAssertFalse(problem.details.contains("sensitive-provider-content"))
            XCTAssertFalse(problem.details.contains("unexpected-private-field"))
            XCTAssertTrue(app.hasKey)
            XCTAssertFalse(mic.running)
            XCTAssertNil(app.bridge)
            XCTAssertTrue(try ledger.usage().isEmpty)
            XCTAssertEqual(LoopbackOpenAIURLProtocol.snapshot().paths, ["/v1/live/sessions"])
            app.startWithoutThreadTools()
            if mode == "unknown" {
                XCTAssertEqual(app.state.live, .off)
                app.issue = nil
                XCTAssertNil(app.requestProblem)
                XCTAssertEqual(app.status, "Ready")
                return
            }
            XCTAssertEqual(app.state.live, .connecting)
        }
        try await waitUntil(timeout: 10, "Sol reply over a real WebRTC connection") {
            app.state.live == .live && app.livePhase == .speaking && mic.playedNonZeroChunks > 2
        }
        let state = try await srv.fetchState()
        XCTAssertEqual(state["rejections"] as? Int, 1)
        let accepted = try XCTUnwrap(state["live_requests"] as? [JSONObject])
        XCTAssertEqual(accepted.count, 1)
        let session = try XCTUnwrap(accepted.first)
        XCTAssertEqual(session["router_model"] as? String, "gpt-6.2-sol")
        XCTAssertEqual(session["store"] as? Bool, false)
        XCTAssertEqual(session["idle_timeout_s"] as? Int, 30)
        XCTAssertEqual((session["wake_policy"] as? JSONObject)?["vad_threshold"] as? Double, 0.35)
        let offered = try XCTUnwrap(session["tools"] as? [String])
        XCTAssertEqual(Set(offered), mode == "tools" ? [] : Set(app.hub.tools.map(\.rawValue)))
        XCTAssertEqual(Set(offered), Set(app.liveTools.map(\.rawValue)))
        XCTAssertTrue(app.hub.connected)
        XCTAssertNil(app.issue)
        XCTAssertNil(app.requestProblem)
        XCTAssertEqual(app.liveRouter, .sol)
        XCTAssertEqual(LoopbackOpenAIURLProtocol.snapshot().paths, Array(repeating: "/v1/live/sessions", count: 2))
        app.handle(.toggleLive)
        try await waitUntil(timeout: 4, "Sol close") { app.state.live == .off }
        XCTAssertEqual(try ledger.usage().map(\.router), [.sol])
        XCTAssertFalse(mic.running)
    }

    func testFirstTurnNeedsRealUplinkBeforeAstraReply() async throws {
        let paths = try resolveBridgePaths()
        let wrapper = try makeLoopbackBridgeWrapper(
            targetBridge: paths.script, metaOutput: tempDir.appendingPathComponent("first-turn.json"))
        let srv = try LiveServerHandle(python: resolveServerPython(fallback: paths.python),
                                       script: liveServerScript, apiKey: Self.testAPIKey,
                                       transcript: Self.expectedTranscript, waitForInput: true)
        self.server = srv
        let mic = SimulatedAudioDevice()
        mic.silent = true
        let runtime = Runtime(offline: true, microphone: mic, screen: SimulatedScreenDevice(),
                              api: makeLoopbackOpenAIClient(port: srv.port), threads: SampleThreads(),
                              windows: { [] }, makeBridge: { LiveBridge(python: paths.python, script: wrapper) },
                              readKey: { Self.testAPIKey })
        let app = Coordinator(runtime: runtime, ledger: try Ledger())
        defer { app.shutDown() }
        app.preferences.router = .astra
        app.preferences.readySound = false // Any audible samples must arrive through WebRTC.
        XCTAssertFalse(app.hub.connected)
        var keys = GestureMachine()
        XCTAssertNil(keys.feed(.down(.control), at: 1))
        app.handle(try XCTUnwrap(keys.feed(.up(.control), at: 1.1)))
        XCTAssertEqual(app.state.live, .connecting)
        try await waitUntil(timeout: 10, "standby with silent audio flow") {
            let snapshot = try await srv.fetchState()
            let peer = snapshot["session"] as? JSONObject
            return app.state.live == .standby && app.livePhase == .listening &&
                ((peer?["audio_frames_total"] as? Int) ?? 0) > 8
        }
        let before = try await srv.fetchState()
        let request = try XCTUnwrap((before["live_requests"] as? [JSONObject])?.first)
        XCTAssertEqual(request["model"] as? String, "gpt-live-1.2")
        XCTAssertEqual(request["router_model"] as? String, "gpt-6.3-astra")
        XCTAssertEqual((request["wake_policy"] as? JSONObject)?["vad_threshold"] as? Double, 0.35)
        XCTAssertTrue((request["tools"] as? [String])?.isEmpty == true)
        XCTAssertEqual((before["session"] as? JSONObject)?["audio_frames_nonzero"] as? Int, 0)
        XCTAssertEqual(mic.playedNonZeroChunks, 0)
        XCTAssertEqual(app.liveLevel, 0)
        XCTAssertTrue(app.captions.isEmpty)

        // The server now waits for eight non-silent frames decoded from Opus.
        // The test cannot inject a wake, transcript, or reply via HTTP.
        mic.silent = false
        try await waitUntil(timeout: 5, "speech, delegation and audible playback") {
            app.state.live == .live && app.livePhase == .speaking && mic.playedNonZeroChunks > 2
        }
        XCTAssertGreaterThan(app.liveLevel, 0)
        XCTAssertEqual(app.captions, "A small stream.")
        XCTAssertTrue(app.activity.contains { $0.text == "Speech recognized by Live" })
        XCTAssertTrue(app.activity.contains { $0.text == "Astra 6.3 received a request" })
        XCTAssertFalse(app.activity.contains { $0.text.contains("creek") || $0.text.contains("small stream") })
        XCTAssertEqual(app.meter?.record.backend, 16_000)
        app.handle(.toggleLive)
        XCTAssertEqual(app.liveLevel, 0)
        XCTAssertTrue(app.captions.isEmpty)
        XCTAssertFalse(mic.running)
        try await waitUntil(timeout: 4, "graceful close") { app.state.live == .off }
        XCTAssertEqual(app.records.first?.router, .astra)
        XCTAssertNil(app.issue)
        XCTAssertEqual(LoopbackOpenAIURLProtocol.snapshot().paths, ["/v1/live/sessions"])
    }

    func testCompleteLoopbackLiveAudioVideoDictationToolAndUsage() async throws {
        let bridgePaths = try resolveBridgePaths()
        let metaURL = tempDir.appendingPathComponent("bridge_meta.json")
        let wrapperURL = try makeLoopbackBridgeWrapper(
            targetBridge: bridgePaths.script,
            metaOutput: metaURL
        )

        // 1. Launch separate local mock OpenAI service + answering aiortc peer on 127.0.0.1.
        let srv = try LiveServerHandle(
            python: resolveServerPython(fallback: bridgePaths.python),
            script: liveServerScript,
            apiKey: Self.testAPIKey,
            transcript: Self.expectedTranscript
        )
        self.server = srv

        // 2. Wire real Coordinator + real OpenAIClient (loopback URLProtocol) + production LiveBridge + SampleThreads.
        let simMic = SimulatedAudioDevice()
        let simScreen = SimulatedScreenDevice()
        let sampleThreads = SampleThreads()
        let openAIClient = makeLoopbackOpenAIClient(port: srv.port)
        let testWindow = CaptureWindow(id: 701, appName: "FieldNotes", title: "Trail Map Loopback")

        let runtime = Runtime(
            offline: true,
            microphone: simMic,
            screen: simScreen,
            api: openAIClient,
            threads: sampleThreads,
            windows: { [testWindow] },
            makeBridge: { LiveBridge(python: bridgePaths.python, script: wrapperURL) },
            readKey: { Self.testAPIKey }
        )

        let ledger = try Ledger()
        let app = Coordinator(runtime: runtime, ledger: ledger)
        defer { app.shutDown() }

        await app.prepare()
        XCTAssertTrue(app.hub.connected)
        XCTAssertEqual(app.hub.tools.count, VoiceTool.allCases.count)
        app.preferences.vocabulary = "Sightline, aiortc"
        app.preferences.polish = true

        // 3. Start Live -> real SDP offer -> URLProtocol stub -> mock /v1/live/sessions -> answering aiortc peer -> session.started.
        app.handle(.toggleLive)
        try await waitUntil(timeout: 10.0, "session.started -> standby") {
            app.state.live == .standby && app.micActive
        }
        XCTAssertNil(app.issue)
        XCTAssertEqual(simMic.startHistory.last, true, "Live must start microphone with voiceProcessing enabled")

        // Verify bridge subprocess loaded the exact expected Python runtime and bridge.py.
        let metaData = try Data(contentsOf: metaURL)
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: metaData) as? JSONObject)
        let bridgePID = try XCTUnwrap(meta["pid"] as? Int)
        XCTAssertGreaterThan(bridgePID, 0)
        XCTAssertEqual(
            meta["bridge_file"] as? String,
            bridgePaths.script.resolvingSymlinksInPath().path
        )
        if let bundle = bridgePaths.bundleRoot {
            let expectedPrefix = bundle.appendingPathComponent("Contents/Resources/Python").resolvingSymlinksInPath().path
            XCTAssertTrue((meta["prefix"] as? String ?? "").hasSuffix("Contents/Resources/Python"))
            XCTAssertTrue((meta["av_file"] as? String ?? "").hasPrefix(expectedPrefix))
            XCTAssertTrue((meta["aiortc_file"] as? String ?? "").hasPrefix(expectedPrefix))
        }

        // Verify /v1/live/sessions request payload and strict loopback-only ICE candidates.
        let stateAfterStart = try await srv.fetchState()
        let liveReqs = try XCTUnwrap(stateAfterStart["live_requests"] as? [JSONObject])
        XCTAssertEqual(liveReqs.count, 1)
        let req0 = liveReqs[0]
        XCTAssertEqual(req0["model"] as? String, "gpt-live-1.2")
        XCTAssertEqual(req0["store"] as? Bool, false)
        XCTAssertEqual(req0["router_model"] as? String, RouterModel.luna.rawValue)
        XCTAssertEqual(req0["offer_has_audio"] as? Bool, true)
        XCTAssertEqual(req0["offer_has_video"] as? Bool, true)
        XCTAssertEqual(req0["offer_has_sendonly"] as? Bool, true)
        XCTAssertEqual(req0["offer_has_h264"] as? Bool, true)
        let offerIPs = try XCTUnwrap(req0["offer_candidates"] as? [String])
        let answerIPs = try XCTUnwrap(req0["answer_candidates"] as? [String])
        XCTAssertFalse(offerIPs.isEmpty)
        XCTAssertFalse(answerIPs.isEmpty)
        XCTAssertTrue(offerIPs.allSatisfy { $0 == "127.0.0.1" || $0 == "::1" }, "Non-loopback offer candidate: \(offerIPs)")
        XCTAssertTrue(answerIPs.allSatisfy { $0 == "127.0.0.1" || $0 == "::1" }, "Non-loopback answer candidate: \(answerIPs)")
        let offeredTools = Set(req0["tools"] as? [String] ?? [])
        XCTAssertEqual(offeredTools, Set(VoiceTool.allCases.map(\.rawValue)))

        // 4. Emit session.resumed + initial transcript delta over real WebRTC oai-events data channel.
        try await srv.emit([
            ["type": "session.resumed"],
            ["type": "session.output_transcript.delta", "delta": "Sightline loopback ready."],
            ["type": "session.usage.updated", "usage": ["seconds": 10, "video_seconds": 0], "context_window": ["usage_ratio": 0.12]],
        ])
        try await waitUntil(timeout: 5.0, "session.resumed -> live") {
            app.state.live == .live && app.captions.contains("Sightline loopback ready.")
        }
        XCTAssertEqual(app.context ?? -1, 0.12, accuracy: 0.001)

        // 5. Verify bidirectional WebRTC audio (outbound Opus + inbound resampled 24kHz PCM16LE).
        try await waitUntil(timeout: 6.0, "bidirectional audio") {
            let st = try await srv.fetchState()
            let sess = st["session"] as? JSONObject
            let remoteNonZero = (sess?["audio_frames_nonzero"] as? Int) ?? 0
            return remoteNonZero > 0 && simMic.playedNonZeroChunks > 0
        }
        XCTAssertEqual(simMic.playedBytes % 2, 0, "Inbound PCM16LE playback must be 2-byte sample aligned")

        // 6. Window sharing -> real H.264 NV12 frame arrives at answering aiortc peer.
        simScreen.nextLuma = 40
        app.chooseWindow()
        try await waitUntil(timeout: 3.0, "window list populated") { !app.windowChoices.isEmpty }
        app.selectWindow(try XCTUnwrap(app.windowChoices.first))
        try await waitUntil(timeout: 6.0, "first H.264 video frame received by peer") {
            let st = try await srv.fetchState()
            let sess = st["session"] as? JSONObject
            let frames = sess?["video_frames"] as? [JSONObject] ?? []
            return frames.count >= 1
        }
        XCTAssertTrue(app.state.sharing)
        XCTAssertTrue(app.hasShared)
        let stateAfterVideo1 = try await srv.fetchState()
        let videoFrames1 = try XCTUnwrap((stateAfterVideo1["session"] as? JSONObject)?["video_frames"] as? [JSONObject])
        XCTAssertEqual(videoFrames1[0]["width"] as? Int, 320)
        XCTAssertEqual(videoFrames1[0]["height"] as? Int, 240)
        let firstLuma = (videoFrames1[0]["mean_y"] as? NSNumber)?.doubleValue ?? 255
        XCTAssertLessThan(firstLuma, 75.0, "First decoded H.264 frame should reflect dark Y=40 NV12 input")

        // 7. Pause Live for dictation -> verify mic/video/playback isolation while dictating -> transcribe via mock OpenAI.
        let videoCountBeforeDictation = videoFrames1.count
        app.handle(.beginHold)
        XCTAssertEqual(app.state.dictation, .listening)
        XCTAssertFalse(app.state.sharing, "Starting dictation must pause window sharing")
        XCTAssertFalse(simScreen.running)
        XCTAssertGreaterThanOrEqual(simMic.flushCount, 1)
        XCTAssertEqual(simMic.startHistory.last, false, "Dictation must disable voiceProcessing")

        // Allow any in-flight UDP packets (~150ms) to drain, then prove zero Live media leaks during dictation.
        try await Task.sleep(for: .milliseconds(150))
        simMic.resetPlaybackCounter()
        try await srv.resetAudioCounter()

        try await waitUntil(timeout: 3.0, "dictation recording duration") {
            app.recordingSeconds >= 0.30
        }
        try await Task.sleep(for: .milliseconds(150))

        let stateDuringDictation = try await srv.fetchState()
        let sessDuringDictation = try XCTUnwrap(stateDuringDictation["session"] as? JSONObject)
        XCTAssertEqual(
            sessDuringDictation["audio_nonzero_since_reset"] as? Int,
            0,
            "Dictation audio must not leak onto the Live WebRTC uplink"
        )
        XCTAssertEqual(
            simMic.playedBytesSinceReset,
            0,
            "Live playback audio must remain muted during dictation"
        )
        let videoCountDuringDictation = (sessDuringDictation["video_frames"] as? [JSONObject])?.count ?? 0
        XCTAssertEqual(videoCountDuringDictation, videoCountBeforeDictation, "No video frames may transmit while paused for dictation")

        // Finish dictation -> real OpenAIClient.transcribe uploads WAV -> mock /v1/audio/transcriptions.
        app.handle(.endHold)
        XCTAssertEqual(app.state.dictation, .transcribing)
        try await waitUntil(timeout: 6.0, "dictation transcription completed") {
            app.state.dictation == .idle
        }
        XCTAssertEqual(app.transcript, Self.expectedTranscript)
        XCTAssertTrue(app.showResult)
        XCTAssertNil(app.issue)

        // Verify mock OpenAI transcription endpoint received valid 24kHz mono WAV + vocabulary keywords.
        let stateAfterDictation = try await srv.fetchState()
        let transcriptions = try XCTUnwrap(stateAfterDictation["transcriptions"] as? [JSONObject])
        XCTAssertEqual(transcriptions.count, 1)
        XCTAssertEqual(transcriptions[0]["model"] as? String, "gpt-transcribe")
        XCTAssertEqual(transcriptions[0]["keywords"] as? [String], ["Sightline", "aiortc"])
        XCTAssertEqual(transcriptions[0]["channels"] as? Int, 1)
        XCTAssertEqual(transcriptions[0]["sampwidth"] as? Int, 2)
        XCTAssertEqual(transcriptions[0]["framerate"] as? Int, 24_000)
        XCTAssertEqual(transcriptions[0]["nonzero_samples"] as? Bool, true)
        XCTAssertGreaterThanOrEqual((transcriptions[0]["nframes"] as? Int) ?? 0, 2_400)

        // Verify Live audio automatically resumed while screen sharing stayed paused (explicit re-share required).
        XCTAssertTrue(app.micActive)
        XCTAssertEqual(simMic.startHistory.last, true)
        XCTAssertFalse(app.state.sharing)
        try await waitUntil(timeout: 5.0, "Live audio resumed after dictation") {
            let st = try await srv.fetchState()
            let sess = st["session"] as? JSONObject
            return ((sess?["audio_nonzero_since_reset"] as? Int) ?? 0) > 0 && simMic.playedBytesSinceReset > 0
        }

        // Explicitly re-share the window with bright luma (Y=210) -> verifies replaceTrack resume without renegotiation.
        simScreen.nextLuma = 210
        app.startScreen()
        try await waitUntil(timeout: 6.0, "resumed bright H.264 video frame received by peer") {
            let st = try await srv.fetchState()
            let sess = st["session"] as? JSONObject
            let frames = sess?["video_frames"] as? [JSONObject] ?? []
            return frames.count > videoCountBeforeDictation
        }
        let stateAfterVideo2 = try await srv.fetchState()
        let videoFrames2 = try XCTUnwrap((stateAfterVideo2["session"] as? JSONObject)?["video_frames"] as? [JSONObject])
        let resumedLuma = (videoFrames2.last?["mean_y"] as? NSNumber)?.doubleValue ?? 0
        XCTAssertGreaterThan(resumedLuma, 170.0, "Resumed H.264 frame should reflect bright Y=210 NV12 input")

        // 8. Safe T3 fake tool proposal over real oai-events -> local approval -> SampleThreads -> tool result + follow-up.
        let delegationID = "deleg_t3_1"
        let responseID = "resp_t3_1"
        let callID = "call_t3_1"
        let toolArgs = #"{"title":"Verify elevation units","message":"Audit all elevation labels on the trail map."}"#
        try await srv.emit([
            [
                "type": "response.event",
                "delegation_id": delegationID,
                "event": ["type": "response.created", "response": ["id": responseID]],
            ],
            [
                "type": "response.event",
                "delegation_id": delegationID,
                "event": [
                    "type": "response.output_item.done",
                    "response_id": responseID,
                    "item": [
                        "type": "function_call",
                        "name": "start_thread",
                        "call_id": callID,
                        "arguments": toolArgs,
                    ],
                ],
            ],
            [
                "type": "response.event",
                "delegation_id": delegationID,
                "event": [
                    "type": "response.completed",
                    "response": [
                        "id": responseID,
                        "status": "completed",
                        "usage": ["input_tokens": 1000, "output_tokens": 200],
                    ],
                ],
            ],
        ])

        try await waitUntil(timeout: 5.0, "T3 tool proposal surfaced for review") {
            app.hub.proposal != nil
        }
        let proposal = try XCTUnwrap(app.hub.proposal)
        XCTAssertEqual(proposal.title, "Start thread")
        XCTAssertTrue(proposal.detail.contains("Verify elevation units"))
        XCTAssertTrue(proposal.detail.contains("New worktree from origin/main"))
        XCTAssertFalse(
            sampleThreads.calls.contains { $0.0 == "t3_thread_launch" },
            "T3 launch must not execute before explicit local approval"
        )

        app.hub.resolve(true)

        try await waitUntil(timeout: 6.0, "T3 tool result and response.create delivered over oai-events") {
            let st = try await srv.fetchState()
            let sess = st["session"] as? JSONObject
            let received = sess?["received_events"] as? [JSONObject] ?? []
            let hasToolOutput = received.contains { ev in
                ev["type"] as? String == "response.item.create" &&
                (ev["item"] as? JSONObject)?["call_id"] as? String == callID
            }
            let hasResponseCreate = received.contains { $0["type"] as? String == "response.create" }
            return hasToolOutput && hasResponseCreate && app.captions.contains("T3 action recorded.")
        }

        // Verify SampleThreads call parameters and sanitized opaque alias returned to OpenAI.
        let launchCall = try XCTUnwrap(sampleThreads.calls.first { $0.0 == "t3_thread_launch" }?.1)
        XCTAssertEqual(launchCall["runtimeMode"] as? String, "approval-required")
        XCTAssertEqual(launchCall["projectId"] as? String, "p")
        XCTAssertEqual((launchCall["workspaceStrategy"] as? JSONObject)?["type"] as? String, "worktree")
        XCTAssertEqual(launchCall["clientRequestId"] as? String, app.hub.operations.first?.id.uuidString)

        let stateAfterTool = try await srv.fetchState()
        let receivedEventsAfterTool = try XCTUnwrap((stateAfterTool["session"] as? JSONObject)?["received_events"] as? [JSONObject])
        let toolOutputEvent = try XCTUnwrap(receivedEventsAfterTool.first {
            $0["type"] as? String == "response.item.create" &&
            ($0["item"] as? JSONObject)?["call_id"] as? String == callID
        })
        let outputJSONStr = try XCTUnwrap((toolOutputEvent["item"] as? JSONObject)?["output"] as? String)
        let outputObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(outputJSONStr.utf8)) as? JSONObject)
        XCTAssertEqual(outputObj["status"] as? String, "running")
        XCTAssertTrue((outputObj["thread"] as? String ?? "").hasPrefix("T"))

        // Wait for SampleThreads's t3_thread_wait to settle and confirm durable journal completion.
        try await waitUntil(timeout: 5.0, "T3 watched operation completed") {
            app.hub.operations.first?.stage == .completed
        }
        XCTAssertEqual(try ledger.operations().first?.stage, .completed)

        // 9. Final session.close -> server replies session.closed with final usage -> clean teardown & reaping.
        app.handle(.toggleLive)
        XCTAssertEqual(app.state.live, .closing)
        XCTAssertFalse(app.micActive)
        XCTAssertFalse(simScreen.running)

        try await waitUntil(timeout: 5.0, "session.closed finalized Live session") {
            app.state.live == .off && app.bridge == nil
        }

        let finalState = try await srv.fetchState()
        let finalReceived = try XCTUnwrap((finalState["session"] as? JSONObject)?["received_events"] as? [JSONObject])
        XCTAssertTrue(finalReceived.contains { $0["type"] as? String == "session.close" })
        XCTAssertTrue(finalReceived.contains { ev in
            ev["type"] as? String == "session.thinking.append" &&
            (ev["content"] as? String ?? "").contains("window is now shared")
        })
        XCTAssertTrue(finalReceived.contains { ev in
            ev["type"] as? String == "session.thinking.append" &&
            (ev["content"] as? String ?? "").contains("Video is paused")
        })

        // Verify persisted usage accounting (Live reconciled + backend Luna tokens + Dictation).
        let usageRecords = try ledger.usage()
        XCTAssertEqual(usageRecords.count, 2)
        let liveRecord = try XCTUnwrap(usageRecords.first { $0.kind == .live })
        let dictationRecord = try XCTUnwrap(usageRecords.first { $0.kind == .dictation })

        // Final server usage: seconds=60 (50_000) + video_seconds=30 (10_000) = 60_000 micro-USD.
        // Backend Luna tokens: resp_t3_1 (1000in/200out -> 200) + resp_followup_1 (500in/100out -> 100) = 300.
        XCTAssertEqual(liveRecord.estimated, false)
        XCTAssertEqual(liveRecord.service, 60_000)
        XCTAssertEqual(liveRecord.backend, 300)
        XCTAssertEqual(liveRecord.total, 60_300)
        let billedSeconds = ceil(Double(try XCTUnwrap(transcriptions[0]["nframes"] as? Int)) / 24_000)
        XCTAssertEqual(dictationRecord.service, UsageRecord.dictation(seconds: billedSeconds).service)
        XCTAssertFalse(dictationRecord.estimated)
        XCTAssertEqual(dictationRecord.backend, 9)
        XCTAssertNil(app.issue)

        // Verify URLProtocol intercepted every OpenAI call and blocked zero stray hosts.
        let stubLog = LoopbackOpenAIURLProtocol.snapshot()
        XCTAssertEqual(stubLog.paths, ["/v1/live/sessions", "/v1/audio/transcriptions", "/v1/responses"])
        XCTAssertTrue(stubLog.rejectedHosts.isEmpty)

        // Verify the ephemeral bridge.py child process was killed and reaped.
        try await waitUntil(timeout: 3.0, "bridge child process reaped") {
            Darwin.kill(pid_t(bridgePID), 0) == -1 && errno == ESRCH
        }
    }

    func testUnauthorizedOpenAIKeyZerosLiveChargeAndReapsBridge() async throws {
        let bridgePaths = try resolveBridgePaths()
        let metaURL = tempDir.appendingPathComponent("bridge_unauth_meta.json")
        let wrapperURL = try makeLoopbackBridgeWrapper(
            targetBridge: bridgePaths.script,
            metaOutput: metaURL
        )

        let srv = try LiveServerHandle(
            python: resolveServerPython(fallback: bridgePaths.python),
            script: liveServerScript,
            apiKey: Self.testAPIKey,
            transcript: Self.expectedTranscript
        )
        self.server = srv

        // Prove the URLProtocol stub blocks any non-OpenAI host before wiring OpenAIClient.
        LoopbackOpenAIURLProtocol.configure(port: srv.port)
        let probeCfg = URLSessionConfiguration.ephemeral
        probeCfg.protocolClasses = [LoopbackOpenAIURLProtocol.self]
        let probeSession = URLSession(configuration: probeCfg)
        defer { probeSession.invalidateAndCancel() }
        do {
            _ = try await probeSession.data(from: URL(string: "https://example.invalid/v1/live/sessions")!)
            XCTFail("URLProtocol stub must block non-api.openai.com hosts")
        } catch {
            XCTAssertEqual(LoopbackOpenAIURLProtocol.snapshot().rejectedHosts, ["https://example.invalid/v1/live/sessions"])
        }

        let openAIClient = makeLoopbackOpenAIClient(port: srv.port)
        let runtime = Runtime(
            offline: true,
            microphone: SimulatedAudioDevice(),
            screen: SimulatedScreenDevice(),
            api: openAIClient,
            threads: SampleThreads(),
            windows: { [] },
            makeBridge: { LiveBridge(python: bridgePaths.python, script: wrapperURL) },
            readKey: { "sk-wrong-loopback-key" }
        )

        let ledger = try Ledger()
        let app = Coordinator(runtime: runtime, ledger: ledger)
        defer { app.shutDown() }

        await app.prepare()
        app.handle(.toggleLive)

        try await waitUntil(timeout: 8.0, "unauthorized Live rejected cleanly") {
            app.state.live == .off && app.issue != nil
        }
        XCTAssertFalse(app.hasKey, "HTTP 401 must clear hasKey")
        XCTAssertEqual(app.issue, ServiceError.unauthorized.localizedDescription)
        let saved = try ledger.usage()
        XCTAssertTrue(saved.isEmpty, "Rejected Live requests must release their reservation")

        let metaData = try Data(contentsOf: metaURL)
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: metaData) as? JSONObject)
        let bridgePID = try XCTUnwrap(meta["pid"] as? Int)
        try await waitUntil(timeout: 3.0, "bridge reaped after 401") {
            Darwin.kill(pid_t(bridgePID), 0) == -1 && errno == ESRCH
        }
    }
}
