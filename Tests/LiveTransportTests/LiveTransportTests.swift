import Darwin
import Foundation
import XCTest
@testable import LiveTransport

final class LiveTransportTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sightline-livetransport-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
        }
        try super.tearDownWithError()
    }

    // MARK: - Path Helpers

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LiveTransportTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    private var transportDir: URL {
        repoRoot.appendingPathComponent("Transport", isDirectory: true)
    }

    private var venvPython: URL {
        transportDir.appendingPathComponent(".venv/bin/python")
    }

    private var bridgeScript: URL {
        transportDir.appendingPathComponent("bridge.py")
    }

    private var mockPeerScript: URL {
        transportDir.appendingPathComponent("mock_peer.py")
    }

    private func mockScript(mode: String) throws -> URL {
        let link = tempDir.appendingPathComponent("mock_\(mode).py")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: mockPeerScript)
        return link
    }

    private func makeNV12(width: Int, height: Int, y: UInt8, u: UInt8 = 128, v: UInt8 = 128) -> Data {
        var data = Data(capacity: width * height * 3 / 2)
        data.append(contentsOf: repeatElement(y, count: width * height))
        let uvPairs = (width * height) / 4
        for _ in 0..<uvPairs {
            data.append(u)
            data.append(v)
        }
        return data
    }

    private func makeTone24k(samples: Int, value: Int16 = 6000) -> Data {
        var data = Data(capacity: samples * 2)
        var le = value.littleEndian
        for _ in 0..<samples {
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func waitUntil(
        timeout: TimeInterval = 5.0,
        pollMs: UInt64 = 15,
        _ condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: pollMs * 1_000_000)
        }
        return await condition()
    }

    // MARK: - Wire Protocol & Sanitizer Unit Tests

    func testWireProtocolFramingAndFragmentation() throws {
        let f1 = try WireProtocol.encode(kind: .offerSDP, payload: Data("v=0\r\n".utf8))
        let f2 = try WireProtocol.encode(kind: .remoteEvent, payload: Data("{\"ok\":true}".utf8))
        var stream = Data()
        stream.append(f1)
        stream.append(f2)

        var decoder = WireFrameDecoder()
        var decoded: [WireFrame] = []
        // Feed 1 byte at a time to stress streaming reassembly.
        for byte in stream {
            decoded.append(contentsOf: try decoder.append(Data([byte])))
        }
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].kind, .offerSDP)
        XCTAssertEqual(String(data: decoded[0].payload, encoding: .utf8), "v=0\r\n")
        XCTAssertEqual(decoded[1].kind, .remoteEvent)
        XCTAssertEqual(String(data: decoded[1].payload, encoding: .utf8), "{\"ok\":true}")
    }

    func testWireProtocolRejectsInvalidVersionKindAndOversize() {
        var decoder = WireFrameDecoder()
        let badVersion = Data([0x02, 0x81, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        XCTAssertThrowsError(try decoder.append(badVersion))

        var decoder2 = WireFrameDecoder()
        let wrongDirection = Data([0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        XCTAssertThrowsError(try decoder2.append(wrongDirection))

        var decoder3 = WireFrameDecoder()
        // Control payload size 300 KiB > 256 KiB cap.
        let oversize = Data([0x01, 0x82, 0x00, 0x00, 0x00, 0x04, 0xB0, 0x00])
        XCTAssertThrowsError(try decoder3.append(oversize))

        // Invalid NV12 dimensions or wrong byte length return nil.
        XCTAssertNil(WireProtocol.encodeVideoNV12(width: 321, height: 240, generation: 1, nv12: Data(count: 321 * 240 * 3 / 2)))
        XCTAssertNil(WireProtocol.encodeVideoNV12(width: 320, height: 240, generation: 1, nv12: Data(count: 100)))
    }

    func testErrorSanitizerStripsSecretsAndControlCharacters() {
        let raw = "Error\nAuthorization: Bearer topSecret12345\tsk-live-abcdef123456 api_key=leakme"
        let safe = ErrorSanitizer.sanitize(raw)
        XCTAssertFalse(safe.contains("\n"))
        XCTAssertFalse(safe.contains("topSecret12345"))
        XCTAssertFalse(safe.contains("sk-live-abcdef123456"))
        XCTAssertFalse(safe.contains("leakme"))
        XCTAssertTrue(safe.contains("[redacted]"))
        XCTAssertLessThanOrEqual(ErrorSanitizer.sanitize(String(repeating: "a", count: 500), limit: 64).count, 64)
    }

    // MARK: - Deterministic Mock Peer Tests

    @MainActor
    func testMockPeerFullLifecycleSanitizedEnvGatesAndReap() async throws {
        // Inject a dummy API key into the current test process env to prove it is NEVER inherited.
        let keyName = "OPENAI_API_KEY"
        let priorKey = getenv(keyName).map { String(cString: $0) }
        setenv(keyName, "sk-test-must-not-leak-into-python", 1)
        defer {
            if let priorKey {
                setenv(keyName, priorKey, 1)
            } else {
                unsetenv(keyName)
            }
        }

        let bridge = LiveBridge(python: venvPython, script: mockPeerScript)
        var events: [[String: Any]] = []
        var audioChunks: [Data] = []
        var failures: [String] = []

        bridge.onEvent = { data in
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                events.append(obj)
            }
        }
        bridge.onAudio = { pcm in
            audioChunks.append(pcm)
        }
        bridge.onFailure = { msg in
            failures.append(msg)
        }

        let offerSDP = try await bridge.offer()
        XCTAssertTrue(offerSDP.contains("m=audio"))
        XCTAssertTrue(offerSDP.contains("m=video"))
        XCTAssertTrue(offerSDP.contains("a=sendonly"))
        XCTAssertTrue(offerSDP.contains("H264"))

        let pid = bridge.childProcessID
        XCTAssertGreaterThan(pid, 0)

        try bridge.accept(answer: "v=0\r\ns=MockAnswer\r\n")

        let started = await waitUntil { events.contains { ($0["type"] as? String) == "session.started" } }
        XCTAssertTrue(started)

        // Verify sanitized environment: OPENAI_API_KEY must NOT be present in child!
        let startedEvent = events.first { ($0["type"] as? String) == "session.started" }
        XCTAssertEqual(startedEvent?["has_openai_key"] as? Bool, false)

        // 1. Verify starts gated off: audio/video sends dropped locally and playback suppressed.
        bridge.send(audio: makeTone24k(samples: 600))
        bridge.send(nv12: makeNV12(width: 320, height: 240, y: 100), width: 320, height: 240)
        bridge.send(event: Data("{\"type\":\"mock.emit_audio\",\"frames\":2}".utf8))
        bridge.send(event: Data("{\"type\":\"mock.stats\"}".utf8))

        let gotInitialStats = await waitUntil {
            events.contains { ($0["type"] as? String) == "mock.stats.reply" }
        }
        XCTAssertTrue(gotInitialStats)
        let stats0 = events.last { ($0["type"] as? String) == "mock.stats.reply" }
        XCTAssertEqual(stats0?["audio_bytes_rx"] as? Int, 0)
        XCTAssertEqual(stats0?["video_frames_rx"] as? Int, 0)
        XCTAssertTrue(audioChunks.isEmpty, "Playback must stay suppressed while playback gate is false")

        // 2. Enable mic, video, playback.
        bridge.setMedia(mic: true, video: true, playback: true)
        let gotGateAudio = await waitUntil { !audioChunks.isEmpty }
        XCTAssertTrue(gotGateAudio)
        XCTAssertEqual(audioChunks.first?.count, 960) // 20ms @ 24kHz mono PCM16LE

        // Send arbitrary-length audio frames (300 + 512 samples) and a valid NV12 frame.
        bridge.send(audio: makeTone24k(samples: 300))
        bridge.send(audio: makeTone24k(samples: 512))
        bridge.send(nv12: makeNV12(width: 320, height: 240, y: 55), width: 320, height: 240)

        // Control frames intentionally preempt lower-priority video frames; poll stats until video lands.
        let gotActiveStats = await waitUntil(timeout: 3.0, pollMs: 30) {
            bridge.send(event: Data("{\"type\":\"mock.stats\"}".utf8))
            guard let reply = events.last(where: { ($0["type"] as? String) == "mock.stats.reply" }) else {
                return false
            }
            return (reply["audio_bytes_rx"] as? Int) == (300 + 512) * 2 &&
                   (reply["video_frames_rx"] as? Int) == 1
        }
        XCTAssertTrue(gotActiveStats)
        let stats1 = events.last { ($0["type"] as? String) == "mock.stats.reply" }
        XCTAssertEqual(stats1?["audio_bytes_rx"] as? Int, (300 + 512) * 2)
        XCTAssertEqual(stats1?["video_frames_rx"] as? Int, 1)
        XCTAssertEqual(stats1?["last_video_dims"] as? [Int], [320, 240])

        // 3. Gate off, send session.close, verify session.closed, then close() immediately kills + reaps.
        bridge.setMedia(mic: false, video: false, playback: false)
        let audioCountAtMute = audioChunks.count
        bridge.send(event: Data("{\"type\":\"mock.emit_audio\",\"frames\":3}".utf8))
        bridge.send(event: Data("{\"type\":\"session.close\"}".utf8))

        let gotClosed = await waitUntil { events.contains { ($0["type"] as? String) == "session.closed" } }
        XCTAssertTrue(gotClosed)
        XCTAssertEqual(audioChunks.count, audioCountAtMute)
        XCTAssertTrue(failures.isEmpty)

        bridge.close()
        // Verify child process is dead and reaped (ESRCH).
        let reaped = await waitUntil(timeout: 2.0) {
            Darwin.kill(pid, 0) == -1 && errno == ESRCH
        }
        XCTAssertTrue(reaped, "Child process \(pid) must be killed and reaped after close()")
        XCTAssertTrue(failures.isEmpty, "Explicit close() must not invoke onFailure")
    }

    @MainActor
    func testInvalidStateAndAnswerValidation() async throws {
        let bridge = LiveBridge(python: venvPython, script: mockPeerScript)
        XCTAssertThrowsError(try bridge.accept(answer: "v=0"))

        _ = try await bridge.offer()
        XCTAssertThrowsError(try bridge.accept(answer: "   "))

        do {
            _ = try await bridge.offer()
            XCTFail("Second offer() must throw")
        } catch let err as LiveBridgeError {
            if case .invalidState = err { } else { XCTFail("Unexpected error: \(err)") }
        }

        bridge.close()
        XCTAssertThrowsError(try bridge.accept(answer: "v=0"))
    }

    @MainActor
    func testFaultStartupCrashAndSecretSanitization() async throws {
        let crashScript = try mockScript(mode: "crash_on_start")
        let bridge = LiveBridge(python: venvPython, script: crashScript)
        var failureMsg: String?
        bridge.onFailure = { failureMsg = $0 }

        do {
            _ = try await bridge.offer()
            XCTFail("Expected startup crash error")
        } catch {
            // Expected
        }

        let gotFailure = await waitUntil { failureMsg != nil }
        XCTAssertTrue(gotFailure)
        XCTAssertFalse(failureMsg?.contains("sk-secret-1234567890") ?? true)
    }

    @MainActor
    func testFaultOfferFailureSanitizesBearerToken() async throws {
        let script = try mockScript(mode: "fail_offer")
        let bridge = LiveBridge(python: venvPython, script: script)
        var failureMsg: String?
        bridge.onFailure = { failureMsg = $0 }

        do {
            _ = try await bridge.offer()
            XCTFail("Expected offer failure")
        } catch let err as LiveBridgeError {
            let text = err.localizedDescription
            XCTAssertFalse(text.contains("secret_token_xyz"))
            XCTAssertTrue(text.contains("[redacted]"))
        }

        let gotFailure = await waitUntil { failureMsg != nil }
        XCTAssertTrue(gotFailure)
        XCTAssertFalse(failureMsg?.contains("secret_token_xyz") ?? true)
    }

    @MainActor
    func testFaultOfferTimeoutKillsAndReapsChild() async throws {
        let hangScript = try mockScript(mode: "hang_offer")
        var cfg = LiveBridgeConfiguration.default
        cfg.offerTimeout = 0.25
        let bridge = LiveBridge(python: venvPython, script: hangScript, configuration: cfg)

        var capturedPID: pid_t = 0
        let pollTask = Task { @MainActor in
            _ = await self.waitUntil(timeout: 0.2) {
                capturedPID = bridge.childProcessID
                return capturedPID > 0
            }
        }

        do {
            _ = try await bridge.offer()
            XCTFail("Expected offerTimeout")
        } catch let err as LiveBridgeError {
            XCTAssertEqual(err, .offerTimeout)
        }
        await pollTask.value

        if capturedPID > 0 {
            let dead = await waitUntil(timeout: 2.0) {
                Darwin.kill(capturedPID, 0) == -1 && errno == ESRCH
            }
            XCTAssertTrue(dead, "Timed out offer child must be killed and reaped")
        }
    }

    @MainActor
    func testOfferTaskCancellationKillsAndReapsChild() async throws {
        let hangScript = try mockScript(mode: "hang_offer")
        let bridge = LiveBridge(python: venvPython, script: hangScript)

        let task = Task { @MainActor in
            try await bridge.offer()
        }
        let spawned = await waitUntil(timeout: 2.0) { bridge.childProcessID > 0 }
        XCTAssertTrue(spawned)
        let pid = bridge.childProcessID

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }

        let dead = await waitUntil(timeout: 2.0) {
            Darwin.kill(pid, 0) == -1 && errno == ESRCH
        }
        XCTAssertTrue(dead, "Cancelled offer child must be killed and reaped")
    }

    @MainActor
    func testFaultBadProtocolFrame() async throws {
        let script = try mockScript(mode: "bad_frame")
        let bridge = LiveBridge(python: venvPython, script: script)
        var failureMsg: String?
        bridge.onFailure = { failureMsg = $0 }

        do {
            _ = try await bridge.offer()
            XCTFail("Expected protocol failure")
        } catch {
            // Expected
        }
        let gotFailure = await waitUntil { failureMsg != nil }
        XCTAssertTrue(gotFailure)
        XCTAssertTrue(failureMsg?.lowercased().contains("protocol") ?? false)
    }

    @MainActor
    func testLargeMicrophoneCallbacksAndVideoGenerationAcrossMute() async throws {
        let bridge = LiveBridge(python: venvPython, script: mockPeerScript)
        defer { bridge.close() }
        var events = [[String: Any]]()
        bridge.onEvent = { data in
            if let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                events.append(event)
            }
        }
        _ = try await bridge.offer()
        try bridge.accept(answer: "v=0\r\n")
        bridge.setMedia(mic: true, video: true, playback: true)
        for _ in 0..<2 { bridge.send(audio: Data(repeating: 77, count: 19_200)) }
        let complete = await waitUntil {
            bridge.send(event: Data("{\"type\":\"mock.stats\"}".utf8))
            return events.contains { ($0["audio_bytes_rx"] as? Int) == 38_400 }
        }
        XCTAssertTrue(complete)
        bridge.setMedia(mic: false, video: true, playback: true)
        bridge.setMedia(mic: false, video: true, playback: false)
        bridge.setMedia(mic: false, video: false, playback: false)
        let received = await waitUntil { events.filter { $0["type"] as? String == "mock.gate" }.count == 4 }
        XCTAssertTrue(received)
        let generations = events.filter { $0["type"] as? String == "mock.gate" }
            .compactMap { $0["generation"] as? Int }
        XCTAssertEqual(generations, [1, 1, 1, 2])
    }

    @MainActor
    func testFaultHeartbeatWatchdogDetectsHungChild() async throws {
        let script = try mockScript(mode: "drop_pong")
        var cfg = LiveBridgeConfiguration.default
        cfg.heartbeatInterval = 0.1
        cfg.heartbeatTimeout = 0.35
        let bridge = LiveBridge(python: venvPython, script: script, configuration: cfg)

        var failureMsg: String?
        bridge.onFailure = { failureMsg = $0 }

        _ = try await bridge.offer()
        let pid = bridge.childProcessID
        try bridge.accept(answer: "v=0\r\ns=SilentPeer\r\n")

        let timedOut = await waitUntil(timeout: 2.5) { failureMsg != nil }
        XCTAssertTrue(timedOut)
        XCTAssertTrue(failureMsg?.lowercased().contains("heartbeat") ?? false)

        let dead = await waitUntil(timeout: 2.0) {
            Darwin.kill(pid, 0) == -1 && errno == ESRCH
        }
        XCTAssertTrue(dead)
    }

    @MainActor
    func testFaultPostAnswerFailureIsSanitizedAndReportedOnce() async throws {
        let bridge = LiveBridge(python: venvPython, script: mockPeerScript)
        var failures: [String] = []
        bridge.onFailure = { failures.append($0) }

        _ = try await bridge.offer()
        try bridge.accept(answer: "FAIL_ON_ANSWER")

        let got = await waitUntil { !failures.isEmpty }
        XCTAssertTrue(got)
        XCTAssertEqual(failures.count, 1)
        XCTAssertFalse(failures[0].contains("sk-test-9999999999"))
        XCTAssertTrue(failures[0].contains("[redacted]"))
    }

    @MainActor
    func testAudioBackpressureDoesNotBlockMainThread() async throws {
        let bridge = LiveBridge(python: venvPython, script: mockPeerScript)
        _ = try await bridge.offer()
        try bridge.accept(answer: "v=0\r\ns=Backpressure\r\n")
        bridge.setMedia(mic: true, video: true, playback: false)

        let start = Date()
        let chunk = makeTone24k(samples: 480)
        let frame = makeNV12(width: 640, height: 360, y: 120)
        // Flood 50 audio frames + 10 video frames synchronously on MainActor.
        for _ in 0..<50 {
            bridge.send(audio: chunk)
        }
        for _ in 0..<10 {
            bridge.send(nv12: frame, width: 640, height: 360)
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 0.25, "Sending media must never block MainActor")
        bridge.close()
    }

    // MARK: - Real End-to-End WebRTC Loopback via LiveBridge + WebRTCBridge (aiortc/PyAV)

    @MainActor
    func testRealWebRTCLoopbackAudioVideoPauseResumeEventsAndTeardown() async throws {
        let loopbackScript = try mockScript(mode: "webrtc_loopback")
        let bridge = LiveBridge(python: venvPython, script: loopbackScript)

        var events: [[String: Any]] = []
        var playbackBytes = 0
        var failures: [String] = []

        bridge.onEvent = { data in
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                events.append(obj)
            }
        }
        bridge.onAudio = { pcm in
            playbackBytes += pcm.count
        }
        bridge.onFailure = { msg in
            failures.append(msg)
        }

        // 1. Real aiortc SDP offer.
        let offerSDP = try await bridge.offer()
        XCTAssertTrue(offerSDP.contains("m=audio"))
        XCTAssertTrue(offerSDP.contains("m=video"))
        XCTAssertTrue(offerSDP.contains("a=sendonly"))
        XCTAssertTrue(offerSDP.contains("H264"))

        let pid = bridge.childProcessID
        XCTAssertGreaterThan(pid, 0)

        // 2. Connect real WebRTCBridge to in-process remote RTCPeerConnection.
        try bridge.accept(answer: "LOOPBACK_AUTO_ANSWER")

        // Wait for real oai-events SCTP data channel round-trip.
        bridge.send(event: Data("{\"type\":\"hello\",\"seq\":1}".utf8))
        let dcReady = await waitUntil(timeout: 6.0) {
            events.contains { ($0["type"] as? String) == "loopback.echo" }
        }
        XCTAssertTrue(dcReady, "Real oai-events data channel must echo JSON")

        // Verify playback stays gated off initially even while remote sends continuous audio.
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(playbackBytes, 0)

        // 3. Open all media gates: push 24kHz arbitrary audio + NV12 frame 1 (dark Y=40).
        bridge.setMedia(mic: true, video: true, playback: true)
        let toneChunk = makeTone24k(samples: 300, value: 12000)
        for _ in 0..<12 {
            bridge.send(audio: toneChunk)
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        bridge.send(nv12: makeNV12(width: 320, height: 240, y: 40), width: 320, height: 240)

        let gotPlayback = await waitUntil(timeout: 4.0) { playbackBytes > 0 }
        XCTAssertTrue(gotPlayback, "Remote audio must be resampled to 24kHz mono PCM16LE")
        XCTAssertEqual(playbackBytes % 2, 0)

        // Query remote peer stats over data channel.
        let gotVideo1 = await waitUntil(timeout: 4.0, pollMs: 120) {
            bridge.send(event: Data("{\"type\":\"loopback.stats\"}".utf8))
            guard let reply = events.last(where: { ($0["type"] as? String) == "loopback.stats.reply" }) else {
                return false
            }
            return ((reply["video_frames"] as? Int) ?? 0) >= 1 &&
                   ((reply["nonzero_audio_frames"] as? Int) ?? 0) >= 1
        }
        XCTAssertTrue(gotVideo1, "Remote peer must receive decoded H264 video and Opus audio")
        let stats1 = events.last { ($0["type"] as? String) == "loopback.stats.reply" }
        let lumas1 = (stats1?["video_luma"] as? [Int]) ?? []
        XCTAssertFalse(lumas1.isEmpty)
        XCTAssertLessThan(lumas1[0], 70)

        // 4. Pause video & playback -> verify detached sender transmits nothing while paused.
        let countBeforePause = (stats1?["video_frames"] as? Int) ?? 0
        bridge.setMedia(mic: false, video: false, playback: false)
        try await Task.sleep(nanoseconds: 150_000_000)
        let playbackAtMute = playbackBytes
        bridge.send(nv12: makeNV12(width: 320, height: 240, y: 120), width: 320, height: 240)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(playbackBytes, playbackAtMute)

        // 5. Resume video -> send bright frame (Y=210) -> verify resumed without renegotiation!
        bridge.setMedia(mic: false, video: true, playback: false)
        try await Task.sleep(nanoseconds: 80_000_000)
        bridge.send(nv12: makeNV12(width: 320, height: 240, y: 210), width: 320, height: 240)

        let gotVideo2 = await waitUntil(timeout: 4.0, pollMs: 120) {
            bridge.send(event: Data("{\"type\":\"loopback.stats\"}".utf8))
            guard let reply = events.last(where: { ($0["type"] as? String) == "loopback.stats.reply" }) else {
                return false
            }
            return ((reply["video_frames"] as? Int) ?? 0) > countBeforePause
        }
        XCTAssertTrue(gotVideo2, "Resumed video track must deliver fresh H264 frame")
        let stats2 = events.last { ($0["type"] as? String) == "loopback.stats.reply" }
        let lumas2 = (stats2?["video_luma"] as? [Int]) ?? []
        XCTAssertGreaterThan(lumas2.last ?? 0, 180)

        // 6. Gate off -> send session.close -> await session.closed -> close() kills + reaps.
        bridge.setMedia(mic: false, video: false, playback: false)
        bridge.send(event: Data("{\"type\":\"session.close\"}".utf8))
        let gotClosed = await waitUntil(timeout: 3.0) {
            events.contains { ($0["type"] as? String) == "session.closed" }
        }
        XCTAssertTrue(gotClosed)
        XCTAssertTrue(failures.isEmpty)

        bridge.close()
        let reaped = await waitUntil(timeout: 2.0) {
            Darwin.kill(pid, 0) == -1 && errno == ESRCH
        }
        XCTAssertTrue(reaped)
    }
}
