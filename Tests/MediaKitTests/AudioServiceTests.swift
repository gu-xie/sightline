@preconcurrency import AVFoundation
import Foundation
import os
import XCTest
@testable import MediaKit

private final class MockAudioEngineBackend: AudioEngineBackend, @unchecked Sendable {
    private struct State {
        var isRunning: Bool = false
        var isVoiceProcessingEnabled: Bool = false
        var hasPlaybackGraph: Bool = false
        var outputFormat: AVAudioFormat?
        var tapHandler: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?
        var installedTapFormat: AVAudioFormat?
        var installedTapBufferSize: AVAudioFrameCount?
        var removeTapCount: Int = 0
        var configHandler: (@Sendable () -> Void)?
        var configuredVoiceProcessingValues: [Bool] = []
        var scheduledBuffers: [(buffer: AVAudioPCMBuffer, completion: @Sendable () -> Void)] = []
        var stopPlayerCount: Int = 0
        var startPlayerCount: Int = 0
        var stopEngineCount: Int = 0
        var rejectNextSchedulePlayback: Bool = false
    }

    let inputFormat: AVAudioFormat
    private let configuredOutputFormat: AVAudioFormat
    var configureError: Error?
    var installTapError: Error?
    var startError: Error?

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        inputFormat: AVAudioFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        )!,
        outputFormat: AVAudioFormat = AudioFormatSpec.makePlaybackFormat(),
        configureError: Error? = nil,
        installTapError: Error? = nil,
        startError: Error? = nil
    ) {
        self.inputFormat = inputFormat
        self.configuredOutputFormat = outputFormat
        self.configureError = configureError
        self.installTapError = installTapError
        self.startError = startError
    }

    var isRunning: Bool { state.withLock { $0.isRunning } }
    var isVoiceProcessingEnabled: Bool { state.withLock { $0.isVoiceProcessingEnabled } }
    var hasPlaybackGraph: Bool { state.withLock { $0.hasPlaybackGraph } }
    var outputFormat: AVAudioFormat? { state.withLockUnchecked { $0.outputFormat } }
    var configuredVoiceProcessingValues: [Bool] { state.withLock { $0.configuredVoiceProcessingValues } }
    var installedTapFormat: AVAudioFormat? { state.withLockUnchecked { $0.installedTapFormat } }
    var installedTapBufferSize: AVAudioFrameCount? { state.withLock { $0.installedTapBufferSize } }
    var removeTapCount: Int { state.withLock { $0.removeTapCount } }
    var stopPlayerCount: Int { state.withLock { $0.stopPlayerCount } }
    var startPlayerCount: Int { state.withLock { $0.startPlayerCount } }
    var stopEngineCount: Int { state.withLock { $0.stopEngineCount } }
    var scheduledBufferCount: Int { state.withLock { $0.scheduledBuffers.count } }

    var rejectNextSchedulePlayback: Bool {
        get { state.withLock { $0.rejectNextSchedulePlayback } }
        set { state.withLock { $0.rejectNextSchedulePlayback = newValue } }
    }

    var onConfigurationChange: (@Sendable () -> Void)? {
        get { state.withLock { $0.configHandler } }
        set { state.withLock { $0.configHandler = newValue } }
    }

    func configure(voiceProcessing: Bool) throws {
        state.withLock { $0.configuredVoiceProcessingValues.append(voiceProcessing) }
        if let configureError {
            throw configureError
        }
        guard AudioFormatSpec.isValidHardwareFormat(inputFormat) else {
            throw AudioServiceError.invalidHardwareFormat(
                sampleRate: inputFormat.sampleRate,
                channels: inputFormat.channelCount
            )
        }
        state.withLock {
            $0.isVoiceProcessingEnabled = voiceProcessing
            // Mirror LiveAudioEngineBackend: dictation is strictly input-only without output graph or player.
            $0.hasPlaybackGraph = voiceProcessing
            $0.outputFormat = voiceProcessing ? configuredOutputFormat : nil
        }
    }

    func installInputTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        handler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws {
        if let installTapError {
            throw installTapError
        }
        state.withLock {
            $0.installedTapBufferSize = bufferSize
            $0.installedTapFormat = format
            $0.tapHandler = handler
        }
    }

    func removeInputTap() {
        state.withLock {
            $0.tapHandler = nil
            $0.removeTapCount += 1
        }
    }

    func prepareAndStart() throws {
        if let startError {
            throw startError
        }
        state.withLock {
            $0.isRunning = true
            if $0.hasPlaybackGraph {
                $0.startPlayerCount += 1
            }
        }
    }

    @discardableResult
    func schedulePlaybackBuffer(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) -> Bool {
        state.withLock { state in
            guard state.isRunning, state.hasPlaybackGraph else {
                return false
            }
            if state.rejectNextSchedulePlayback {
                state.rejectNextSchedulePlayback = false
                return false
            }
            state.scheduledBuffers.append((buffer, completion))
            return true
        }
    }

    func startPlayerIfNeeded() {
        state.withLock {
            guard $0.hasPlaybackGraph else { return }
            $0.startPlayerCount += 1
        }
    }

    func stopPlayer() {
        let completions = state.withLock { state -> [@Sendable () -> Void] in
            guard state.hasPlaybackGraph else { return [] }
            state.stopPlayerCount += 1
            let pending = state.scheduledBuffers.map(\.completion)
            state.scheduledBuffers.removeAll()
            return pending
        }
        // Mirror AVAudioPlayerNode.stop() firing completion callbacks for cancelled buffers.
        for completion in completions {
            completion()
        }
    }

    func stopEngine() {
        state.withLock {
            $0.isRunning = false
            $0.hasPlaybackGraph = false
            $0.outputFormat = nil
            $0.stopEngineCount += 1
        }
    }

    // MARK: - Synthetic test drivers

    func setRunning(_ running: Bool) {
        state.withLock { $0.isRunning = running }
    }

    func emitTapBuffer(_ buffer: AVAudioPCMBuffer, time: AVAudioTime = AVAudioTime(hostTime: mach_absolute_time())) {
        let handler = state.withLock { $0.tapHandler }
        handler?(buffer, time)
    }

    /// Captures the currently installed tap closure so tests can simulate late audio-thread
    /// callbacks racing after `stop()`, `finishInput()`, or `start()`.
    func currentTapHandler() -> (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)? {
        state.withLock { $0.tapHandler }
    }

    func fireConfigurationChange() {
        let handler = state.withLock { $0.configHandler }
        handler?()
    }

    func completeOldestScheduledPlayback(fireCount: Int = 1) {
        let completion = state.withLock { state -> (@Sendable () -> Void)? in
            guard !state.scheduledBuffers.isEmpty else { return nil }
            return state.scheduledBuffers.removeFirst().completion
        }
        for _ in 0..<fireCount {
            completion?()
        }
    }
}

private final class SyntheticClock: Sendable {
    private let current: OSAllocatedUnfairLock<TimeInterval>

    init(initial: TimeInterval = 100.0) {
        self.current = OSAllocatedUnfairLock(initialState: initial)
    }

    func now() -> TimeInterval {
        current.withLock { $0 }
    }

    func advance(by seconds: TimeInterval) {
        current.withLock { $0 += seconds }
    }
}

private final class SyntheticHostTimeClock: Sendable {
    private let current: OSAllocatedUnfairLock<UInt64>

    init(initial: UInt64 = 10_000) {
        self.current = OSAllocatedUnfairLock(initialState: initial)
    }

    func now() -> UInt64 {
        current.withLock { $0 }
    }

    func advance(by ticks: UInt64) {
        current.withLock { $0 &+= ticks }
    }

    func set(_ value: UInt64) {
        current.withLock { $0 = value }
    }
}

@MainActor
final class AudioServiceTests: XCTestCase {
    func testStartDictationVsLiveVoiceProcessingAndStartupFailureSafety() throws {
        let dictationBackend = MockAudioEngineBackend()
        let liveBackend = MockAudioEngineBackend()
        let failingAECBackend = MockAudioEngineBackend(
            configureError: AudioServiceError.voiceProcessingUnavailable("No voice processing on device")
        )
        var queue: [MockAudioEngineBackend] = [dictationBackend, liveBackend, failingAECBackend]

        let service = AudioService(backendFactory: { queue.removeFirst() })

        try service.start(voiceProcessing: false)
        XCTAssertTrue(service.isActive)
        XCTAssertEqual(dictationBackend.configuredVoiceProcessingValues, [false])
        XCTAssertFalse(dictationBackend.isVoiceProcessingEnabled)
        XCTAssertFalse(dictationBackend.hasPlaybackGraph)
        XCTAssertNil(dictationBackend.outputFormat)
        XCTAssertEqual(dictationBackend.startPlayerCount, 0)

        try service.start(voiceProcessing: true)
        XCTAssertEqual(dictationBackend.stopEngineCount, 1)
        XCTAssertEqual(liveBackend.configuredVoiceProcessingValues, [true])
        XCTAssertTrue(liveBackend.isVoiceProcessingEnabled)
        XCTAssertTrue(liveBackend.hasPlaybackGraph)
        XCTAssertNotNil(liveBackend.outputFormat)
        XCTAssertEqual(liveBackend.startPlayerCount, 1)

        XCTAssertThrowsError(try service.start(voiceProcessing: true)) { error in
            XCTAssertEqual(
                error as? AudioServiceError,
                .voiceProcessingUnavailable("No voice processing on device")
            )
        }
        XCTAssertFalse(service.isActive)
        XCTAssertGreaterThanOrEqual(failingAECBackend.stopEngineCount, 1)
    }

    func testDictationIsInputOnlyWithoutPlaybackGraphAndIgnoresPlayCalls() throws {
        let backend = MockAudioEngineBackend()
        let service = AudioService(backendFactory: { backend })

        try service.start(voiceProcessing: false)
        XCTAssertFalse(backend.hasPlaybackGraph)
        XCTAssertNil(backend.outputFormat)
        XCTAssertEqual(backend.startPlayerCount, 0)

        service.play(makePCM16Chunk(sample: 2_000, frames: 480))
        service.flushPlayback()

        XCTAssertEqual(backend.scheduledBufferCount, 0)
        XCTAssertEqual(backend.stopPlayerCount, 0)
        XCTAssertEqual(backend.startPlayerCount, 0)
        XCTAssertEqual(service.inFlightPlaybackCount, 0)
        XCTAssertEqual(service.queuedPlaybackCount, 0)
        service.stop()
    }

    func testInstallTapUsesNilFormatAndAdaptsToActualTapFormatMismatch() async throws {
        let negotiated48kStereo = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        let actual441Mono = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)
        )
        let backend = MockAudioEngineBackend(inputFormat: negotiated48kStereo)
        let service = AudioService(backendFactory: { backend })

        var received = Data()
        let gotAll = expectation(description: "Received full 400 ms adapted 44.1 kHz audio")
        service.onPCM = { chunk in
            received.append(chunk)
            if received.count >= 19_000 {
                gotAll.fulfill()
            }
        }

        try service.start(voiceProcessing: false)
        // Must pass nil format to installTap to avoid ObjC format-mismatch NSException,
        // and request 100 ms buffer size (within AVAudioNode.h [100, 400] ms range).
        XCTAssertNil(backend.installedTapFormat)
        XCTAssertEqual(backend.installedTapBufferSize, 4_800)

        // Emit a real 400 ms callback at a DIFFERENT actual format (44.1 kHz mono, 17,640 frames).
        let mismatchBuffer = try makeSineBuffer(format: actual441Mono, frames: 17_640, frequency: 750, amplitude: 0.5)
        backend.emitTapBuffer(mismatchBuffer)

        await fulfillment(of: [gotAll], timeout: 2.0)
        XCTAssertEqual(received.count % 2, 0)
        XCTAssertEqual(service.droppedCaptureChunkCount, 0)
        service.stop()

        // Also verify installTap failure cleans up cleanly without throwing an ObjC crash.
        let failingTapBackend = MockAudioEngineBackend(
            installTapError: AudioServiceError.invalidHardwareFormat(sampleRate: 0, channels: 0)
        )
        let failingService = AudioService(backendFactory: { failingTapBackend })
        XCTAssertThrowsError(try failingService.start(voiceProcessing: false)) { error in
            XCTAssertEqual(error as? AudioServiceError, .invalidHardwareFormat(sampleRate: 0, channels: 0))
        }
        XCTAssertFalse(failingService.isActive)
        XCTAssertGreaterThanOrEqual(failingTapBackend.stopEngineCount, 1)
    }

    func test400msBurstsSplitDeliveryPreservesFirstAndFinalSamplesInDictationAndLive() async throws {
        let wireFormat = AudioFormatSpec.makeWireFormat()

        for voiceProcessing in [false, true] {
            let backend = MockAudioEngineBackend(inputFormat: wireFormat)
            let service = AudioService(backendFactory: { backend })

            // Two back-to-back 400 ms callbacks (+ 3 extra trailing samples on chunk 2 = 9,603 samples)
            // so we prove split delivery preserves the very first sample, middle boundary, AND final odd-slice remainder.
            let samples1: [Int16] = (0..<9_600).map { Int16(truncatingIfNeeded: $0 + 1) }
            let samples2: [Int16] = (0..<9_603).map { Int16(truncatingIfNeeded: 10_000 + $0) }
            let expectedSamples = samples1 + samples2
            let expectedBytes = expectedSamples.count * 2

            var deliveredChunks: [Data] = []
            var reassembled = Data()
            let gotAll = expectation(description: "Received full 2x400ms burst (voiceProcessing=\(voiceProcessing))")
            service.onPCM = { chunk in
                deliveredChunks.append(chunk)
                reassembled.append(chunk)
                if reassembled.count >= expectedBytes {
                    gotAll.fulfill()
                }
            }

            try service.start(voiceProcessing: voiceProcessing)
            let buf1 = try makeSequentialInt16Buffer(format: wireFormat, samples: samples1)
            let buf2 = try makeSequentialInt16Buffer(format: wireFormat, samples: samples2)

            // Emit both 400 ms callbacks synchronously in a burst before MainActor drains.
            backend.emitTapBuffer(buf1)
            backend.emitTapBuffer(buf2)

            await fulfillment(of: [gotAll], timeout: 2.0)

            XCTAssertEqual(service.droppedCaptureChunkCount, 0, "Zero drops in normal 2x 400 ms burst")
            XCTAssertGreaterThan(deliveredChunks.count, 2, "Large 400 ms payloads should split into smaller delivery slices")
            for chunk in deliveredChunks {
                XCTAssertEqual(chunk.count % 2, 0)
                XCTAssertLessThanOrEqual(chunk.count, AudioFormatSpec.defaultDeliveryChunkBytes)
            }

            let decoded = decodeInt16LE(reassembled)
            XCTAssertEqual(decoded.count, expectedSamples.count)
            XCTAssertEqual(decoded.first, expectedSamples.first, "Very first captured sample must match")
            XCTAssertEqual(decoded.last, expectedSamples.last, "Very final captured sample must match")
            XCTAssertEqual(decoded, expectedSamples, "Full 2x 400 ms burst must match sample-for-sample")
            service.stop()
        }
    }

    func testEndToEndSyntheticCaptureConversionDelivers24kMonoPCM16() async throws {
        let backend = MockAudioEngineBackend()
        let service = AudioService(backendFactory: { backend })

        var received: [Data] = []
        let gotChunk = expectation(description: "Received converted 24kHz PCM16 chunk")
        service.onPCM = { data in
            received.append(data)
            if received.count == 1 {
                gotChunk.fulfill()
            }
        }

        try service.start(voiceProcessing: false)

        let buffer = try makeConstantBuffer(format: backend.inputFormat, frames: 960, value: 0.5)
        DispatchQueue.global(qos: .userInitiated).async {
            backend.emitTapBuffer(buffer)
        }

        await fulfillment(of: [gotChunk], timeout: 2.0)
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received[0].count % 2, 0)
        XCTAssertGreaterThan(received[0].count, 800) // ~480 samples * 2 bytes = 960 bytes
        service.stop()
    }

    func testStopAndQuickRestartNeverDeliverAudioFromStoppedSession() async throws {
        let wireFormat = AudioFormatSpec.makeWireFormat()
        let backend1 = MockAudioEngineBackend(inputFormat: wireFormat)
        let backend2 = MockAudioEngineBackend(inputFormat: wireFormat)
        var backends = [backend1, backend2]

        let service = AudioService(backendFactory: { backends.removeFirst() })

        var deliveredMarkers: [Int16] = []
        let session2Delivered = expectation(description: "Session 2 audio delivered")
        service.onPCM = { data in
            if data.count >= 2 {
                let sample = data.withUnsafeBytes { raw -> Int16 in
                    let lo = UInt16(raw[0])
                    let hi = UInt16(raw[1])
                    return Int16(bitPattern: lo | (hi << 8))
                }
                deliveredMarkers.append(sample)
                if sample == 2_222 {
                    session2Delivered.fulfill()
                }
            }
        }

        try service.start(voiceProcessing: false)
        let staleTapClosure = try XCTUnwrap(backend1.currentTapHandler())

        // Enqueue session 1 audio (marker 1111), scheduling a MainActor drain task,
        // then IMMEDIATELY stop() and start() session 2 before that drain runs!
        let session1Buffer = try makeInt16Buffer(format: wireFormat, frames: 480, sample: 1_111)
        staleTapClosure(session1Buffer, AVAudioTime(hostTime: mach_absolute_time()))

        service.stop()
        try service.start(voiceProcessing: true)

        // Fire the stale tap closure from session 1 AGAIN after session 2 has already started!
        staleTapClosure(session1Buffer, AVAudioTime(hostTime: mach_absolute_time()))

        // Emit distinct marker 2222 from session 2.
        let session2Buffer = try makeInt16Buffer(format: wireFormat, frames: 480, sample: 2_222)
        backend2.emitTapBuffer(session2Buffer)

        await fulfillment(of: [session2Delivered], timeout: 2.0)
        await Task.yield()

        XCTAssertEqual(deliveredMarkers, [2_222], "No audio from stopped session 1 may ever be delivered")
        service.stop()
    }

    func testOnPCMCallingStopSuppressesRemainingQueuedChunks() async throws {
        let wireFormat = AudioFormatSpec.makeWireFormat()
        let backend = MockAudioEngineBackend(inputFormat: wireFormat)
        let service = AudioService(backendFactory: { backend })

        var callbackCount = 0
        let firstChunk = expectation(description: "First chunk received")
        service.onPCM = { _ in
            callbackCount += 1
            service.stop()
            firstChunk.fulfill()
        }

        try service.start(voiceProcessing: false)
        let buf = try makeInt16Buffer(format: wireFormat, frames: 120, sample: 500)
        backend.emitTapBuffer(buf)
        backend.emitTapBuffer(buf)
        backend.emitTapBuffer(buf)

        await fulfillment(of: [firstChunk], timeout: 2.0)
        await Task.yield()

        XCTAssertEqual(callbackCount, 1, "Stopping inside onPCM must immediately suppress remaining chunks")
    }

    func testPlaybackBoundedQueueAndFlushPlayback() async throws {
        let backend = MockAudioEngineBackend()
        let playbackQueue = BoundedPlaybackQueue(maxBytes: 1_920, maxBuffers: 2, maxInFlight: 2)
        let service = AudioService(backendFactory: { backend }, playbackQueue: playbackQueue)

        // play() while stopped is a safe no-op.
        let chunk = makePCM16Chunk(sample: 1_000, frames: 480) // 960 bytes
        service.play(chunk)
        XCTAssertEqual(backend.scheduledBufferCount, 0)

        try service.start(voiceProcessing: true)

        // Enqueue 6 chunks: 2 scheduled in-flight, 2 kept in queue, 2 oldest dropped.
        for i in 1...6 {
            service.play(makePCM16Chunk(sample: Int16(i * 100), frames: 480))
        }
        XCTAssertEqual(backend.scheduledBufferCount, 2)
        XCTAssertEqual(service.inFlightPlaybackCount, 2)
        XCTAssertEqual(service.droppedPlaybackBufferCount, 2)

        // Flush clears queued audio, stops player, restarts player for next speech.
        let startCountBeforeFlush = backend.startPlayerCount
        service.flushPlayback()
        XCTAssertEqual(backend.stopPlayerCount, 1)
        XCTAssertEqual(backend.startPlayerCount, startCountBeforeFlush + 1)
        XCTAssertEqual(backend.scheduledBufferCount, 0)
        XCTAssertEqual(service.inFlightPlaybackCount, 0)

        // Subsequent playback schedules immediately after flush.
        service.play(makePCM16Chunk(sample: 7_777, frames: 240))
        XCTAssertEqual(backend.scheduledBufferCount, 1)
        XCTAssertEqual(service.inFlightPlaybackCount, 1)
        backend.completeOldestScheduledPlayback()
        await Task.yield()
        XCTAssertEqual(backend.scheduledBufferCount, 0)
        XCTAssertEqual(service.inFlightPlaybackCount, 0)

        service.stop()
    }

    func testNoPlaybackSlotLeakOnEngineStopRejectedScheduleOrDuplicateCompletion() async throws {
        let backend = MockAudioEngineBackend()
        let playbackQueue = BoundedPlaybackQueue(maxBytes: 10_000, maxBuffers: 10, maxInFlight: 2)
        let service = AudioService(backendFactory: { backend }, playbackQueue: playbackQueue)

        try service.start(voiceProcessing: true)

        // 1. Rejected schedule releases slot immediately instead of leaking it.
        backend.rejectNextSchedulePlayback = true
        service.play(makePCM16Chunk(sample: 100, frames: 240))
        XCTAssertEqual(service.inFlightPlaybackCount, 0, "Rejected schedule must release in-flight slot")
        XCTAssertEqual(backend.scheduledBufferCount, 0)

        // 2. Duplicate completion callback on a scheduled buffer only decrements once.
        service.play(makePCM16Chunk(sample: 200, frames: 240))
        service.play(makePCM16Chunk(sample: 300, frames: 240))
        XCTAssertEqual(service.inFlightPlaybackCount, 2)
        backend.completeOldestScheduledPlayback(fireCount: 2)
        await Task.yield()
        XCTAssertEqual(service.inFlightPlaybackCount, 1, "Duplicate completion must not double-decrement")
        backend.completeOldestScheduledPlayback()
        await Task.yield()
        XCTAssertEqual(service.inFlightPlaybackCount, 0)

        // 3. Engine stops before MainActor pump runs -> queued buffers do NOT leak in-flight slots.
        service.play(makePCM16Chunk(sample: 400, frames: 240))
        service.play(makePCM16Chunk(sample: 500, frames: 240))
        service.play(makePCM16Chunk(sample: 600, frames: 240))
        service.play(makePCM16Chunk(sample: 700, frames: 240))
        XCTAssertEqual(service.inFlightPlaybackCount, 2)
        XCTAssertEqual(service.queuedPlaybackCount, 2)

        backend.setRunning(false)
        backend.completeOldestScheduledPlayback()
        backend.completeOldestScheduledPlayback()
        try await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(service.inFlightPlaybackCount, 0, "Stopped engine must not leak in-flight playback slots")
        XCTAssertEqual(service.queuedPlaybackCount, 2, "Unscheduled queued buffers remain unpopped when engine is stopped")

        // When engine is running again and play() resumes, both slots are available!
        backend.setRunning(true)
        service.play(makePCM16Chunk(sample: 800, frames: 240))
        XCTAssertEqual(service.inFlightPlaybackCount, 2)
        XCTAssertEqual(backend.scheduledBufferCount, 2)

        service.stop()
    }

    func testDeviceChangeRebuildsGraphWithNewHardwareFormat() async throws {
        let format1 = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let format2 = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false)
        )
        let backend1 = MockAudioEngineBackend(inputFormat: format1)
        let backend2 = MockAudioEngineBackend(inputFormat: format2)
        var backends = [backend1, backend2]

        let service = AudioService(
            backendFactory: { backends.removeFirst() },
            configChangeDebounceNanoseconds: 20_000_000,
            maxDebounceDelayNanoseconds: 60_000_000
        )
        var failures: [String] = []
        service.onFailure = { failures.append($0) }

        let gotRebuiltPCM = expectation(description: "Received PCM after route rebuild")
        service.onPCM = { data in
            if !data.isEmpty {
                gotRebuiltPCM.fulfill()
            }
        }

        try service.start(voiceProcessing: true)
        let oldTap = try XCTUnwrap(backend1.currentTapHandler())

        // Trigger route change on backend 1 -> debounces and rebuilds using backend 2 with voiceProcessing: true.
        backend1.fireConfigurationChange()
        try await Task.sleep(nanoseconds: 60_000_000)

        XCTAssertTrue(service.isActive)
        XCTAssertEqual(backend1.stopEngineCount, 1)
        XCTAssertEqual(backend2.configuredVoiceProcessingValues, [true])
        XCTAssertTrue(backend2.isRunning)
        XCTAssertTrue(failures.isEmpty)

        // Late tap from old backend 1 is ignored.
        oldTap(try makeConstantBuffer(format: format1, frames: 480, value: 0.25), AVAudioTime(hostTime: mach_absolute_time()))

        // New backend 2 emits 44.1 kHz stereo audio and converts cleanly.
        backend2.emitTapBuffer(try makeConstantBuffer(format: format2, frames: 882, value: 0.5))
        await fulfillment(of: [gotRebuiltPCM], timeout: 2.0)
        service.stop()
    }

    func testConfigChangeBurstDebouncesIntoSingleRebuild() async throws {
        let wireFormat = AudioFormatSpec.makeWireFormat()
        let backend1 = MockAudioEngineBackend(inputFormat: wireFormat)
        let backend2 = MockAudioEngineBackend(inputFormat: wireFormat)
        var createdCount = 0
        let backends = [backend1, backend2]

        let service = AudioService(
            backendFactory: {
                let backend = backends[createdCount]
                createdCount += 1
                return backend
            },
            configChangeDebounceNanoseconds: 30_000_000,
            maxDebounceDelayNanoseconds: 120_000_000
        )

        var deliveredDuringDebounce = 0
        service.onPCM = { _ in deliveredDuringDebounce += 1 }

        try service.start(voiceProcessing: true)
        let staleTap = try XCTUnwrap(backend1.currentTapHandler())

        // Fire a rapid burst of 5 configuration changes within 20 ms.
        for _ in 0..<5 {
            backend1.fireConfigurationChange()
            try await Task.sleep(nanoseconds: 4_000_000)
        }

        // Old tap is immediately muted during debounce.
        XCTAssertEqual(backend1.removeTapCount, 1)
        staleTap(try makeInt16Buffer(format: wireFormat, frames: 240, sample: 999), AVAudioTime(hostTime: mach_absolute_time()))

        try await Task.sleep(nanoseconds: 70_000_000)

        XCTAssertEqual(createdCount, 2, "5 rapid config changes must coalesce into a single rebuild")
        XCTAssertEqual(deliveredDuringDebounce, 0, "Stale tap audio during debounce must not leak")
        XCTAssertTrue(service.isActive)
        XCTAssertTrue(backend2.isRunning)
        service.stop()
    }

    func testRepeatedConfigChangeRebuildLoopTripsCircuitBreakerAndFailsSafely() async throws {
        let clock = SyntheticClock(initial: 100.0)
        var createdBackends: [MockAudioEngineBackend] = []
        let service = AudioService(
            backendFactory: {
                let b = MockAudioEngineBackend()
                createdBackends.append(b)
                return b
            },
            configChangeDebounceNanoseconds: 10_000_000,
            maxDebounceDelayNanoseconds: 30_000_000,
            maxRebuildsInWindow: 3,
            rebuildWindowSeconds: 10.0,
            now: { clock.now() }
        )

        let failed = expectation(description: "Circuit breaker triggers onFailure on rebuild loop")
        var reportedMessage: String?
        service.onFailure = { message in
            reportedMessage = message
            failed.fulfill()
        }

        try service.start(voiceProcessing: true)
        XCTAssertEqual(createdBackends.count, 1)

        // Trigger 4 successive config changes inside the 10 s window (3 allowed rebuilds; 4th trips breaker).
        for expectedTotal in 2...4 {
            createdBackends.last?.fireConfigurationChange()
            try await Task.sleep(nanoseconds: 35_000_000)
            clock.advance(by: 0.5)
            XCTAssertEqual(createdBackends.count, expectedTotal)
            XCTAssertTrue(service.isActive)
        }

        // 4th config change exceeds maxRebuildsInWindow = 3 -> stops safely without creating backend #5.
        createdBackends.last?.fireConfigurationChange()
        await fulfillment(of: [failed], timeout: 2.0)

        XCTAssertEqual(createdBackends.count, 4, "Circuit breaker must stop before creating a 5th backend")
        XCTAssertFalse(service.isActive)
        XCTAssertGreaterThanOrEqual(createdBackends.last?.stopEngineCount ?? 0, 1)
        XCTAssertTrue(reportedMessage?.localizedCaseInsensitiveContains("stabilize") == true)
    }

    func testConfigChangesOutsideWindowDoNotTripCircuitBreaker() async throws {
        let clock = SyntheticClock(initial: 100.0)
        var createdBackends: [MockAudioEngineBackend] = []
        let service = AudioService(
            backendFactory: {
                let b = MockAudioEngineBackend()
                createdBackends.append(b)
                return b
            },
            configChangeDebounceNanoseconds: 10_000_000,
            maxDebounceDelayNanoseconds: 30_000_000,
            maxRebuildsInWindow: 2,
            rebuildWindowSeconds: 5.0,
            now: { clock.now() }
        )

        var failureCount = 0
        service.onFailure = { _ in failureCount += 1 }

        try service.start(voiceProcessing: true)

        // 4 legitimate route changes separated by 10 s (> 5 s window) must all succeed.
        for i in 1...4 {
            clock.advance(by: 10.0)
            createdBackends.last?.fireConfigurationChange()
            try await Task.sleep(nanoseconds: 35_000_000)
            XCTAssertEqual(createdBackends.count, i + 1)
            XCTAssertTrue(service.isActive)
        }
        XCTAssertEqual(failureCount, 0)
        service.stop()
    }

    func testDeviceChangeFailureStopsServiceAndReportsOnFailureWithoutDowngradingAEC() async throws {
        let backend1 = MockAudioEngineBackend()
        let failingBackend2 = MockAudioEngineBackend(
            configureError: AudioServiceError.voiceProcessingUnavailable("Headset removed")
        )
        var backends = [backend1, failingBackend2]

        let service = AudioService(
            backendFactory: { backends.removeFirst() },
            configChangeDebounceNanoseconds: 15_000_000,
            maxDebounceDelayNanoseconds: 45_000_000
        )
        let failed = expectation(description: "onFailure called on route rebuild error")
        var reportedError: String?
        service.onFailure = { message in
            reportedError = message
            failed.fulfill()
        }

        try service.start(voiceProcessing: true)
        backend1.fireConfigurationChange()

        await fulfillment(of: [failed], timeout: 2.0)
        XCTAssertFalse(service.isActive)
        XCTAssertEqual(failingBackend2.configuredVoiceProcessingValues, [true])
        XCTAssertNotNil(reportedError)
        XCTAssertTrue(reportedError?.contains("Audio route change failed") == true)
    }

    func testStaleConfigurationChangeAfterStopIsIgnored() async throws {
        let backend1 = MockAudioEngineBackend()
        let service = AudioService(
            backendFactory: { backend1 },
            configChangeDebounceNanoseconds: 10_000_000,
            maxDebounceDelayNanoseconds: 30_000_000
        )

        var failureCalled = false
        service.onFailure = { _ in failureCalled = true }

        try service.start(voiceProcessing: false)
        let staleConfigHandler = backend1.onConfigurationChange
        service.stop()

        staleConfigHandler?()
        try await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertFalse(service.isActive)
        XCTAssertFalse(failureCalled)
    }

    func testSetInputMutedFencesQueuedInputLeavesPlaybackAvailableAndResetsOnStartStop() async throws {
        let wireFormat = AudioFormatSpec.makeWireFormat()
        let hostClock = SyntheticHostTimeClock(initial: 10_000)
        let backend1 = MockAudioEngineBackend(inputFormat: wireFormat)
        let backend2 = MockAudioEngineBackend(inputFormat: wireFormat)
        let backend3 = MockAudioEngineBackend(inputFormat: wireFormat)
        var backends = [backend1, backend2, backend3]

        let service = AudioService(
            backendFactory: { backends.removeFirst() },
            hostTimeNow: { hostClock.now() },
            maxReliableHostTimeAge: 5_000
        )

        var deliveredMarkers: [Int16] = []
        service.onPCM = { data in
            if let first = decodeInt16LE(data).first {
                deliveredMarkers.append(first)
            }
        }

        // Calling setInputMuted while stopped is a safe no-op.
        service.setInputMuted(true)
        XCTAssertFalse(service.isInputMuted)

        try service.start(voiceProcessing: true)
        XCTAssertFalse(service.isInputMuted)

        // Calling setInputMuted(false) when already unmuted must NOT drop the next buffer.
        service.setInputMuted(false)
        hostClock.advance(by: 100)
        backend1.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 101),
            time: AVAudioTime(hostTime: hostClock.now() - 50)
        )
        await Task.yield()
        XCTAssertEqual(deliveredMarkers, [101])

        // Queue unmuted audio BEFORE MainActor drains, then immediately mute -> queued input is fenced!
        hostClock.advance(by: 100)
        backend1.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 202),
            time: AVAudioTime(hostTime: hostClock.now() - 50)
        )
        service.setInputMuted(true)
        XCTAssertTrue(service.isInputMuted)

        // Additional tap audio while muted is dropped.
        hostClock.advance(by: 100)
        backend1.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 303),
            time: AVAudioTime(hostTime: hostClock.now() - 50)
        )
        await Task.yield()
        XCTAssertEqual(deliveredMarkers, [101], "Queued and muted input must never be delivered")

        // Playback stays fully available while input is muted!
        service.play(makePCM16Chunk(sample: 4_000, frames: 240))
        XCTAssertEqual(backend1.scheduledBufferCount, 1)
        XCTAssertEqual(service.inFlightPlaybackCount, 1)
        service.flushPlayback()
        XCTAssertEqual(backend1.stopPlayerCount, 1)
        service.play(makePCM16Chunk(sample: 4_001, frames: 240))
        XCTAssertEqual(backend1.scheduledBufferCount, 1)

        // stop() resets mute; starting a new session begins unmuted.
        service.stop()
        XCTAssertFalse(service.isInputMuted)

        try service.start(voiceProcessing: false)
        XCTAssertFalse(service.isInputMuted)
        hostClock.advance(by: 100)
        backend2.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 404),
            time: AVAudioTime(hostTime: hostClock.now() - 50)
        )
        await Task.yield()
        XCTAssertEqual(deliveredMarkers, [101, 404])

        // Muting and calling start() directly (without explicit stop) also resets mute.
        service.setInputMuted(true)
        XCTAssertTrue(service.isInputMuted)
        try service.start(voiceProcessing: false)
        XCTAssertFalse(service.isInputMuted)
        hostClock.advance(by: 100)
        backend3.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 505),
            time: AVAudioTime(hostTime: hostClock.now() - 50)
        )
        await Task.yield()
        XCTAssertEqual(deliveredMarkers, [101, 404, 505])
        service.stop()
    }

    func testSetInputMutedFencesTapSpanningUnmuteWithReliableAndUnreliableHostTime() async throws {
        let wireFormat = AudioFormatSpec.makeWireFormat()
        let hostClock = SyntheticHostTimeClock(initial: 10_000)
        let backend = MockAudioEngineBackend(inputFormat: wireFormat)
        let service = AudioService(
            backendFactory: { backend },
            hostTimeNow: { hostClock.now() },
            maxReliableHostTimeAge: 50_000
        )

        var deliveredMarkers: [Int16] = []
        service.onPCM = { data in
            if let first = decodeInt16LE(data).first {
                deliveredMarkers.append(first)
            }
        }

        try service.start(voiceProcessing: true)

        // 1. Reliable AVAudioTime hostTime fence: drop buffers captured before or spanning unmute.
        service.setInputMuted(true)
        hostClock.set(20_000)
        service.setInputMuted(false) // unmuteHostTime = 20_000

        hostClock.set(20_100)
        // Captured while muted (started at 19_500 < 20_000) -> dropped.
        backend.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 111),
            time: AVAudioTime(hostTime: 19_500)
        )
        // Spanned unmute (started at 19_950 < 20_000) -> dropped.
        backend.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 222),
            time: AVAudioTime(hostTime: 19_950)
        )
        // Exact boundary (started at 20_000 == unmuteHostTime) -> dropped.
        backend.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 333),
            time: AVAudioTime(hostTime: 20_000)
        )
        // Strictly post-unmute (started at 20_010 > 20_000, <= 20_200) -> accepted!
        hostClock.set(20_200)
        backend.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 444),
            time: AVAudioTime(hostTime: 20_010)
        )
        await Task.yield()
        XCTAssertEqual(deliveredMarkers, [444])

        // 2. Unreliable AVAudioTime (isHostTimeValid == false): skip the next non-empty buffer.
        service.setInputMuted(true)
        hostClock.set(30_000)
        service.setInputMuted(false)
        hostClock.set(30_100)

        let invalidTime = AVAudioTime(sampleTime: 4_800, atRate: 24_000)
        XCTAssertFalse(invalidTime.isHostTimeValid)

        // Empty 0-frame buffer must NOT consume the unreliable skip fence.
        let emptyBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: wireFormat, frameCapacity: 16))
        emptyBuffer.frameLength = 0
        backend.emitTapBuffer(emptyBuffer, time: invalidTime)

        // First real non-empty buffer after unmute is skipped.
        backend.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 555),
            time: invalidTime
        )
        // Second non-empty buffer is accepted.
        backend.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 666),
            time: invalidTime
        )
        await Task.yield()
        XCTAssertEqual(deliveredMarkers, [444, 666])

        // 3. Bogus future hostTime (> now) is treated as unreliable and skipped rather than falsely passing.
        service.setInputMuted(true)
        hostClock.set(40_000)
        service.setInputMuted(false)
        hostClock.set(40_100)

        backend.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 777),
            time: AVAudioTime(hostTime: 45_000) // future relative to now (40_100)
        )
        backend.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 888),
            time: AVAudioTime(hostTime: 40_050)
        )
        await Task.yield()
        XCTAssertEqual(deliveredMarkers, [444, 666, 888])

        service.stop()
    }

    func testRapidMuteUnmuteNeverLeaksQueuedOrInFlightAudio() async throws {
        let wireFormat = AudioFormatSpec.makeWireFormat()
        let hostClock = SyntheticHostTimeClock(initial: 10_000)
        let backend = MockAudioEngineBackend(inputFormat: wireFormat)
        let service = AudioService(
            backendFactory: { backend },
            hostTimeNow: { hostClock.now() },
            maxReliableHostTimeAge: 50_000
        )

        var deliveredMarkers: [Int16] = []
        service.onPCM = { data in
            if let first = decodeInt16LE(data).first {
                deliveredMarkers.append(first)
            }
        }

        try service.start(voiceProcessing: true)

        // 1. Deterministic ABA race: queued audio + rapid mute/unmute/mute/unmute before drain runs.
        hostClock.set(10_100)
        backend.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 1_111),
            time: AVAudioTime(hostTime: 10_050)
        )
        service.setInputMuted(true)
        hostClock.set(10_200)
        service.setInputMuted(false)
        service.setInputMuted(true)
        hostClock.set(10_300)
        service.setInputMuted(false) // latest unmuteHostTime = 10_300

        // Spanning buffer from the brief middle unmute/mute window (10_250 <= 10_300) -> dropped.
        hostClock.set(10_400)
        backend.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 2_222),
            time: AVAudioTime(hostTime: 10_250)
        )
        // Strictly post-latest-unmute buffer (10_350 > 10_300) -> delivered.
        backend.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 3_333),
            time: AVAudioTime(hostTime: 10_350)
        )
        await Task.yield()
        XCTAssertEqual(deliveredMarkers, [3_333])

        // 2. Re-entrant onPCM calling rapid mute + unmute suppresses remaining chunks from the same drain.
        deliveredMarkers.removeAll()
        var reentrantMuted = false
        service.onPCM = { data in
            if let first = decodeInt16LE(data).first {
                deliveredMarkers.append(first)
                if !reentrantMuted {
                    reentrantMuted = true
                    service.setInputMuted(true)
                    hostClock.advance(by: 100)
                    service.setInputMuted(false)
                }
            }
        }
        hostClock.advance(by: 100)
        let t = hostClock.now() - 20
        backend.emitTapBuffer(try makeInt16Buffer(format: wireFormat, frames: 120, sample: 4_001), time: AVAudioTime(hostTime: t))
        backend.emitTapBuffer(try makeInt16Buffer(format: wireFormat, frames: 120, sample: 4_002), time: AVAudioTime(hostTime: t))
        backend.emitTapBuffer(try makeInt16Buffer(format: wireFormat, frames: 120, sample: 4_003), time: AVAudioTime(hostTime: t))
        await Task.yield()
        XCTAssertEqual(deliveredMarkers, [4_001], "Re-entrant mute/unmute inside onPCM must suppress remaining queued chunks")

        // 3. Multi-threaded race: background audio thread firing buffers captured while muted vs MainActor rapid toggles.
        let leakedMutedSample = OSAllocatedUnfairLock(initialState: false)
        service.onPCM = { data in
            let samples = decodeInt16LE(data)
            if samples.contains(-9_999) {
                leakedMutedSample.withLock { $0 = true }
            }
        }

        // Capture a buffer tagged with muted marker -9999 and hostTime BEFORE every unmute.
        let mutedBuffer = try makeInt16Buffer(format: wireFormat, frames: 240, sample: -9_999)
        let postUnmuteBuffer = try makeInt16Buffer(format: wireFormat, frames: 240, sample: 7_777)
        let stopWorker = OSAllocatedUnfairLock(initialState: false)
        let workerDone = expectation(description: "Concurrent tap worker finished")

        let capturedMuteTime = OSAllocatedUnfairLock<UInt64>(initialState: hostClock.now())
        DispatchQueue.global(qos: .userInitiated).async {
            while !stopWorker.withLock({ $0 }) {
                let mutedStart = capturedMuteTime.withLock { $0 }
                backend.emitTapBuffer(mutedBuffer, time: AVAudioTime(hostTime: mutedStart))
                backend.emitTapBuffer(postUnmuteBuffer, time: AVAudioTime(hostTime: hostClock.now()))
            }
            workerDone.fulfill()
        }

        for _ in 0..<40 {
            service.setInputMuted(true)
            hostClock.advance(by: 50)
            capturedMuteTime.withLock { $0 = hostClock.now() }
            hostClock.advance(by: 50)
            service.setInputMuted(false)
            hostClock.advance(by: 50)
            await Task.yield()
        }

        stopWorker.withLock { $0 = true }
        await fulfillment(of: [workerDone], timeout: 2.0)
        await Task.yield()
        XCTAssertFalse(leakedMutedSample.withLock { $0 }, "Muted/spanning samples must never leak across rapid concurrent mute/unmute")

        service.stop()
    }

    func testSetInputMutedPreservesMuteAcrossRouteRebuild() async throws {
        let format1 = AudioFormatSpec.makeWireFormat()
        let format2 = AudioFormatSpec.makeWireFormat()
        let format3 = AudioFormatSpec.makeWireFormat()
        let backend1 = MockAudioEngineBackend(inputFormat: format1)
        let backend2 = MockAudioEngineBackend(inputFormat: format2)
        let backend3 = MockAudioEngineBackend(inputFormat: format3)
        var backends = [backend1, backend2, backend3]
        let hostClock = SyntheticHostTimeClock(initial: 10_000)

        let service = AudioService(
            backendFactory: { backends.removeFirst() },
            configChangeDebounceNanoseconds: 15_000_000,
            maxDebounceDelayNanoseconds: 45_000_000,
            hostTimeNow: { hostClock.now() },
            maxReliableHostTimeAge: 5_000
        )

        var deliveredMarkers: [Int16] = []
        service.onPCM = { data in
            if let first = decodeInt16LE(data).first {
                deliveredMarkers.append(first)
            }
        }

        try service.start(voiceProcessing: true)
        service.setInputMuted(true)
        XCTAssertTrue(service.isInputMuted)

        // Trigger route rebuild while muted.
        backend1.fireConfigurationChange()
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(service.isActive)
        XCTAssertTrue(service.isInputMuted, "Mute state must survive route rebuild")
        XCTAssertTrue(backend2.isRunning)

        // Audio emitted on rebuilt backend while still muted must NOT leak.
        hostClock.advance(by: 100)
        backend2.emitTapBuffer(
            try makeInt16Buffer(format: format2, frames: 120, sample: 1_111),
            time: AVAudioTime(hostTime: hostClock.now() - 20)
        )
        await Task.yield()
        XCTAssertTrue(deliveredMarkers.isEmpty)

        // Playback still works on rebuilt backend while muted.
        service.play(makePCM16Chunk(sample: 5_000, frames: 240))
        XCTAssertEqual(backend2.scheduledBufferCount, 1)

        // Unmuting after rebuild fences spanning buffer and accepts post-unmute buffer on backend 2.
        hostClock.advance(by: 100)
        let unmuteTick = hostClock.now()
        service.setInputMuted(false)
        XCTAssertFalse(service.isInputMuted)

        hostClock.advance(by: 100)
        backend2.emitTapBuffer(
            try makeInt16Buffer(format: format2, frames: 120, sample: 2_222),
            time: AVAudioTime(hostTime: unmuteTick - 10)
        )
        backend2.emitTapBuffer(
            try makeInt16Buffer(format: format2, frames: 120, sample: 3_333),
            time: AVAudioTime(hostTime: unmuteTick + 20)
        )
        await Task.yield()
        XCTAssertEqual(deliveredMarkers, [3_333])

        // Muting DURING the debounce window is also preserved onto backend 3!
        backend2.fireConfigurationChange()
        service.setInputMuted(true)
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(service.isActive)
        XCTAssertTrue(service.isInputMuted)
        XCTAssertTrue(backend3.isRunning)
        hostClock.advance(by: 100)
        backend3.emitTapBuffer(
            try makeInt16Buffer(format: format3, frames: 120, sample: 4_444),
            time: AVAudioTime(hostTime: hostClock.now() - 10)
        )
        await Task.yield()
        XCTAssertEqual(deliveredMarkers, [3_333], "Mute applied during debounce must be preserved after rebuild")

        service.stop()
    }

    func testFinishInputAtomicallyRevokesAndDrainsQueuedPCMWithNoLateReplays() async throws {
        let wireFormat = AudioFormatSpec.makeWireFormat()
        let hostClock = SyntheticHostTimeClock(initial: 10_000)
        let backend1 = MockAudioEngineBackend(inputFormat: wireFormat)
        let backend2 = MockAudioEngineBackend(inputFormat: wireFormat)
        let backend3 = MockAudioEngineBackend(inputFormat: wireFormat)
        let backend4 = MockAudioEngineBackend(inputFormat: wireFormat)
        var backends = [backend1, backend2, backend3, backend4]

        let service = AudioService(
            backendFactory: { backends.removeFirst() },
            configChangeDebounceNanoseconds: 15_000_000,
            maxDebounceDelayNanoseconds: 45_000_000,
            hostTimeNow: { hostClock.now() },
            maxReliableHostTimeAge: 5_000
        )

        // Calling finishInput() while stopped returns empty Data safely.
        XCTAssertTrue(service.finishInput().isEmpty)

        // 1. Standard dictation stop: drain queued PCM synchronously before stop() with zero late replays.
        var streamed = Data()
        var lateCallbackCount = 0
        var finishedInput = false
        service.onPCM = { chunk in
            if finishedInput {
                lateCallbackCount += 1
            } else {
                streamed.append(chunk)
            }
        }

        try service.start(voiceProcessing: false)
        let staleTap1 = try XCTUnwrap(backend1.currentTapHandler())

        let samples1: [Int16] = (0..<240).map { Int16($0 + 1) }
        let samples2: [Int16] = (0..<360).map { Int16(1_000 + $0) }
        let samples3: [Int16] = (0..<180).map { Int16(2_000 + $0) }

        // Deliver chunk 1 through normal onPCM path.
        hostClock.advance(by: 50)
        backend1.emitTapBuffer(
            try makeSequentialInt16Buffer(format: wireFormat, samples: samples1),
            time: AVAudioTime(hostTime: hostClock.now())
        )
        await Task.yield()
        XCTAssertEqual(decodeInt16LE(streamed), samples1)

        // Tap captures chunks 2 and 3 right before user presses Stop (MainActor drain has NOT run yet).
        hostClock.advance(by: 50)
        backend1.emitTapBuffer(
            try makeSequentialInt16Buffer(format: wireFormat, samples: samples2),
            time: AVAudioTime(hostTime: hostClock.now())
        )
        hostClock.advance(by: 50)
        backend1.emitTapBuffer(
            try makeSequentialInt16Buffer(format: wireFormat, samples: samples3),
            time: AVAudioTime(hostTime: hostClock.now())
        )

        // finishInput() atomically revokes input, removes tap, and drains chunks 2+3 BEFORE stop().
        finishedInput = true
        let trailing = service.finishInput()
        XCTAssertEqual(backend1.removeTapCount, 1)
        XCTAssertEqual(decodeInt16LE(trailing), samples2 + samples3)

        // Late tap callback firing after finishInput() is ignored; scheduled MainActor drain does not replay.
        staleTap1(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 9_999),
            AVAudioTime(hostTime: hostClock.now())
        )
        await Task.yield()
        XCTAssertEqual(lateCallbackCount, 0, "No late onPCM replay allowed after finishInput()")

        // Second finishInput() before stop() returns empty Data and does not double-remove tap.
        XCTAssertTrue(service.finishInput().isEmpty)
        XCTAssertEqual(backend1.removeTapCount, 1)
        service.stop()

        // 2. Re-entrant onPCM calling finishInput() mid-400ms-split-drain preserves every sample once.
        let burstA: [Int16] = (0..<9_600).map { Int16(truncatingIfNeeded: $0 + 1) } // 19,200 B (4 slices of 4,800 B)
        let burstB: [Int16] = (0..<600).map { Int16(truncatingIfNeeded: 20_000 + $0) }
        var reentrantStreamed = Data()
        var reentrantTail = Data()
        var reentrantCallbacks = 0
        let firstSliceReceived = expectation(description: "First slice triggered re-entrant finishInput")
        service.onPCM = { slice in
            reentrantCallbacks += 1
            reentrantStreamed.append(slice)
            if reentrantCallbacks == 1 {
                reentrantTail = service.finishInput()
                firstSliceReceived.fulfill()
            }
        }

        try service.start(voiceProcessing: false)
        backend2.emitTapBuffer(
            try makeSequentialInt16Buffer(format: wireFormat, samples: burstA),
            time: AVAudioTime(hostTime: hostClock.now())
        )
        backend2.emitTapBuffer(
            try makeSequentialInt16Buffer(format: wireFormat, samples: burstB),
            time: AVAudioTime(hostTime: hostClock.now())
        )
        await fulfillment(of: [firstSliceReceived], timeout: 2.0)
        await Task.yield()

        XCTAssertEqual(reentrantCallbacks, 1, "No further onPCM slices may fire after re-entrant finishInput()")
        XCTAssertEqual(decodeInt16LE(reentrantStreamed + reentrantTail), burstA + burstB)
        service.stop()

        // 3. finishInput() while muted returns empty Data and cannot be re-enabled by setInputMuted(false).
        var postMuteFinishCallbacks = 0
        service.onPCM = { _ in postMuteFinishCallbacks += 1 }
        try service.start(voiceProcessing: false)
        let staleTap3 = try XCTUnwrap(backend3.currentTapHandler())
        backend3.emitTapBuffer(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 777),
            time: AVAudioTime(hostTime: hostClock.now())
        )
        service.setInputMuted(true)
        XCTAssertTrue(service.finishInput().isEmpty)
        service.setInputMuted(false)
        hostClock.advance(by: 50)
        staleTap3(
            try makeInt16Buffer(format: wireFormat, frames: 120, sample: 888),
            AVAudioTime(hostTime: hostClock.now())
        )
        await Task.yield()
        XCTAssertEqual(postMuteFinishCallbacks, 0)
        service.stop()

        // 4. finishInput() while a route rebuild is pending cancels the rebuild so no late tap is installed.
        var postRebuildCallbacks = 0
        service.onPCM = { _ in postRebuildCallbacks += 1 }
        try service.start(voiceProcessing: false)
        backend4.fireConfigurationChange()
        XCTAssertTrue(service.finishInput().isEmpty)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(backends.isEmpty, "No new backend should be created after finishInput() cancelled rebuild")
        XCTAssertEqual(postRebuildCallbacks, 0)
        service.stop()
    }
}

private func makeConstantBuffer(
    format: AVAudioFormat,
    frames: AVAudioFrameCount,
    value: Float
) throws -> AVAudioPCMBuffer {
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    let channels = try XCTUnwrap(buffer.floatChannelData)
    for ch in 0..<Int(format.channelCount) {
        for i in 0..<Int(frames) {
            channels[ch][i] = value
        }
    }
    return buffer
}

private func makeSineBuffer(
    format: AVAudioFormat,
    frames: AVAudioFrameCount,
    frequency: Double,
    amplitude: Double
) throws -> AVAudioPCMBuffer {
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    let channels = try XCTUnwrap(buffer.floatChannelData)
    for ch in 0..<Int(format.channelCount) {
        for i in 0..<Int(frames) {
            channels[ch][i] = Float(amplitude * sin(2.0 * Double.pi * frequency * Double(i) / format.sampleRate))
        }
    }
    return buffer
}

private func makeInt16Buffer(
    format: AVAudioFormat,
    frames: AVAudioFrameCount,
    sample: Int16
) throws -> AVAudioPCMBuffer {
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    let data = try XCTUnwrap(buffer.int16ChannelData)[0]
    for i in 0..<Int(frames) {
        data[i] = sample
    }
    return buffer
}

private func makeSequentialInt16Buffer(
    format: AVAudioFormat,
    samples: [Int16]
) throws -> AVAudioPCMBuffer {
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
    buffer.frameLength = AVAudioFrameCount(samples.count)
    let data = try XCTUnwrap(buffer.int16ChannelData)[0]
    for (i, sample) in samples.enumerated() {
        data[i] = sample
    }
    return buffer
}

private func decodeInt16LE(_ data: Data) -> [Int16] {
    let count = data.count / 2
    var result: [Int16] = []
    result.reserveCapacity(count)
    data.withUnsafeBytes { raw in
        for i in 0..<count {
            let lo = UInt16(raw[i * 2])
            let hi = UInt16(raw[i * 2 + 1])
            result.append(Int16(bitPattern: lo | (hi << 8)))
        }
    }
    return result
}

private func makePCM16Chunk(sample: Int16, frames: Int) -> Data {
    var data = Data(capacity: frames * 2)
    var le = sample.littleEndian
    for _ in 0..<frames {
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    return data
}
