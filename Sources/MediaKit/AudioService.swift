@preconcurrency import AVFoundation
import Foundation
import os

protocol AudioEngineBackend: AnyObject, Sendable {
    var inputFormat: AVAudioFormat { get }
    var outputFormat: AVAudioFormat? { get }
    var isRunning: Bool { get }
    var isVoiceProcessingEnabled: Bool { get }
    var hasPlaybackGraph: Bool { get }
    var onConfigurationChange: (@Sendable () -> Void)? { get set }

    func configure(voiceProcessing: Bool) throws
    func installInputTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        handler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws
    func removeInputTap()
    func prepareAndStart() throws
    @discardableResult
    func schedulePlaybackBuffer(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) -> Bool
    func startPlayerIfNeeded()
    func stopPlayer()
    func stopEngine()
}

final class LiveAudioEngineBackend: AudioEngineBackend, @unchecked Sendable {
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var configObserver: NSObjectProtocol?
    private var tapInstalled = false
    private var playerAttached = false
    private let configHandlerLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    private(set) var inputFormat: AVAudioFormat = AudioFormatSpec.makePlaybackFormat()
    private(set) var outputFormat: AVAudioFormat?

    var onConfigurationChange: (@Sendable () -> Void)? {
        get { configHandlerLock.withLock { $0 } }
        set { configHandlerLock.withLock { $0 = newValue } }
    }

    var isRunning: Bool {
        engine?.isRunning ?? false
    }

    var isVoiceProcessingEnabled: Bool {
        engine?.inputNode.isVoiceProcessingEnabled ?? false
    }

    var hasPlaybackGraph: Bool {
        playerAttached && playerNode != nil
    }

    func configure(voiceProcessing: Bool) throws {
        stopEngine()

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode

        if voiceProcessing {
            do {
                try inputNode.setVoiceProcessingEnabled(true)
            } catch {
                throw AudioServiceError.voiceProcessingUnavailable(error.localizedDescription)
            }
            guard inputNode.isVoiceProcessingEnabled else {
                throw AudioServiceError.voiceProcessingUnavailable("Voice processing did not activate on input node.")
            }
        } else if inputNode.isVoiceProcessingEnabled {
            try? inputNode.setVoiceProcessingEnabled(false)
        }

        // Negotiate actual hardware input format AFTER setting voice processing mode.
        let negotiatedInput = inputNode.outputFormat(forBus: 0)
        guard AudioFormatSpec.isValidHardwareFormat(negotiatedInput) else {
            throw AudioServiceError.invalidHardwareFormat(
                sampleRate: negotiatedInput.sampleRate,
                channels: negotiatedInput.channelCount
            )
        }

        if voiceProcessing {
            // Only instantiate output/mixer/player nodes for Live AEC mode.
            // Dictation remains strictly input-only without touching outputNode or mainMixerNode.
            let outputNode = newEngine.outputNode
            let negotiatedOutput = outputNode.outputFormat(forBus: 0)
            guard AudioFormatSpec.isValidHardwareFormat(negotiatedOutput) else {
                throw AudioServiceError.invalidHardwareFormat(
                    sampleRate: negotiatedOutput.sampleRate,
                    channels: negotiatedOutput.channelCount
                )
            }

            let player = AVAudioPlayerNode()
            newEngine.attach(player)
            // Connecting player -> mainMixerNode -> outputNode in the same engine feeds the
            // playback reference directly through VoiceProcessingIO for hardware AEC.
            newEngine.connect(player, to: newEngine.mainMixerNode, format: AudioFormatSpec.makePlaybackFormat())

            self.outputFormat = negotiatedOutput
            self.playerNode = player
            self.playerAttached = true
        } else {
            self.outputFormat = nil
            self.playerNode = nil
            self.playerAttached = false
        }

        self.inputFormat = negotiatedInput
        self.engine = newEngine

        let handlerLock = self.configHandlerLock
        self.configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { _ in
            let callback = handlerLock.withLock { $0 }
            callback?()
        }
    }

    func installInputTap(
        bufferSize: AVAudioFrameCount,
        format _: AVAudioFormat?,
        handler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws {
        guard let engine else {
            throw AudioServiceError.engineStartFailed("Audio engine is not configured.")
        }
        let inputNode = engine.inputNode
        let actualBusFormat = inputNode.outputFormat(forBus: 0)
        guard AudioFormatSpec.isValidHardwareFormat(actualBusFormat) else {
            throw AudioServiceError.invalidHardwareFormat(
                sampleRate: actualBusFormat.sampleRate,
                channels: actualBusFormat.channelCount
            )
        }
        if tapInstalled {
            inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }

        let effectiveBufferSize: AVAudioFrameCount
        if actualBusFormat.sampleRate != inputFormat.sampleRate {
            effectiveBufferSize = AudioFormatSpec.preferredTapBufferFrames(for: actualBusFormat.sampleRate)
        } else {
            effectiveBufferSize = bufferSize
        }
        self.inputFormat = actualBusFormat

        // Always pass `format: nil` so AVAudioNode taps the live bus format directly and
        // never throws an uncatchable ObjC NSException on negotiated-vs-actual format mismatch.
        inputNode.installTap(onBus: 0, bufferSize: effectiveBufferSize, format: nil) { buffer, time in
            handler(buffer, time)
        }
        tapInstalled = true
    }

    func removeInputTap() {
        guard let engine, tapInstalled else { return }
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    func prepareAndStart() throws {
        guard let engine else {
            throw AudioServiceError.engineStartFailed("Audio engine is not configured.")
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw AudioServiceError.engineStartFailed(error.localizedDescription)
        }
        if playerAttached {
            startPlayerIfNeeded()
        }
    }

    @discardableResult
    func schedulePlaybackBuffer(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) -> Bool {
        guard let engine, engine.isRunning, let playerNode, playerAttached else {
            return false
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
        guard playerNode.isPlaying else {
            return false
        }
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
            completion()
        }
        return true
    }

    func startPlayerIfNeeded() {
        guard let engine, engine.isRunning, let playerNode, playerAttached else { return }
        if !playerNode.isPlaying {
            playerNode.play()
        }
    }

    func stopPlayer() {
        guard let playerNode, playerAttached else { return }
        playerNode.stop()
    }

    func stopEngine() {
        configHandlerLock.withLock { $0 = nil }
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        if let engine {
            if tapInstalled {
                engine.inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            if let playerNode, playerAttached {
                playerNode.stop()
            }
            engine.stop()
            engine.reset()
        }
        playerAttached = false
        playerNode = nil
        outputFormat = nil
        engine = nil
    }

    deinit {
        stopEngine()
    }
}

/// Lock-protected cleanup box so `AudioService.deinit` can tear down resources safely
/// without crossing actor isolation boundaries.
private final class AudioBackendBox: @unchecked Sendable {
    private struct State {
        var backend: AudioEngineBackend?
        var rebuildTask: Task<Void, Never>?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var backend: AudioEngineBackend? {
        get { lock.withLock { $0.backend } }
        set { lock.withLock { $0.backend = newValue } }
    }

    func setRebuildTask(_ task: Task<Void, Never>?) {
        let previous = lock.withLock { state -> Task<Void, Never>? in
            let old = state.rebuildTask
            state.rebuildTask = task
            return old
        }
        previous?.cancel()
    }

    func clearRebuildTask() {
        lock.withLock { state in
            state.rebuildTask = nil
        }
    }

    func cancelRebuildTask() {
        let previous = lock.withLock { state -> Task<Void, Never>? in
            let old = state.rebuildTask
            state.rebuildTask = nil
            return old
        }
        previous?.cancel()
    }

    func takeBackendAndStop() {
        let existing = lock.withLock { state -> AudioEngineBackend? in
            let old = state.backend
            state.backend = nil
            return old
        }
        existing?.onConfigurationChange = nil
        existing?.stopEngine()
    }

    func takeAllAndStop() {
        let (existing, task) = lock.withLock { state -> (AudioEngineBackend?, Task<Void, Never>?) in
            let old = (state.backend, state.rebuildTask)
            state.backend = nil
            state.rebuildTask = nil
            return old
        }
        task?.cancel()
        existing?.onConfigurationChange = nil
        existing?.stopEngine()
    }
}

@MainActor
public final class AudioService {
    public var onPCM: ((Data) -> Void)?
    public var onFailure: ((String) -> Void)?

    private let backendFactory: () -> AudioEngineBackend
    private let captureQueue: BoundedCaptureQueue
    private let playbackQueue: BoundedPlaybackQueue
    private let deliveryChunkBytes: Int
    private let configChangeDebounceNanoseconds: UInt64
    private let maxDebounceDelayNanoseconds: UInt64
    private let maxRebuildsInWindow: Int
    private let rebuildWindowSeconds: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private let hostTimeNow: @Sendable () -> UInt64
    private let maxReliableHostTimeAge: UInt64
    private let backendBox = AudioBackendBox()

    private var playbackConverter: PlaybackPCMConverter?
    private var isRunning: Bool = false
    private(set) var isInputMuted: Bool = false
    private var isInputFinished: Bool = false
    private var activeVoiceProcessing: Bool = false
    private var activeSessionGeneration: UInt64 = 0
    private var activeEngineToken: UInt64 = 0
    private var activeTapGeneration: UInt64 = 0
    private var activeInputEpoch: UInt64 = 0
    private var pendingDrainChunks: [Data] = []
    private var pendingDrainOffset: Int = 0
    private var isRebuildPending: Bool = false
    private var debounceStartedAt: TimeInterval?
    private var rebuildTimestamps: [TimeInterval] = []

    public convenience init() {
        self.init(
            backendFactory: { LiveAudioEngineBackend() },
            captureQueue: BoundedCaptureQueue(),
            playbackQueue: BoundedPlaybackQueue()
        )
    }

    init(
        backendFactory: @escaping () -> AudioEngineBackend,
        captureQueue: BoundedCaptureQueue = BoundedCaptureQueue(),
        playbackQueue: BoundedPlaybackQueue = BoundedPlaybackQueue(),
        deliveryChunkBytes: Int = AudioFormatSpec.defaultDeliveryChunkBytes,
        configChangeDebounceNanoseconds: UInt64 = 100_000_000,
        maxDebounceDelayNanoseconds: UInt64 = 300_000_000,
        maxRebuildsInWindow: Int = 3,
        rebuildWindowSeconds: TimeInterval = 10.0,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        hostTimeNow: @escaping @Sendable () -> UInt64 = { mach_absolute_time() },
        maxReliableHostTimeAge: UInt64 = AVAudioTime.hostTime(forSeconds: 5.0)
    ) {
        self.backendFactory = backendFactory
        self.captureQueue = captureQueue
        self.playbackQueue = playbackQueue
        self.deliveryChunkBytes = max(AudioFormatSpec.bytesPerSample, deliveryChunkBytes & ~1)
        self.configChangeDebounceNanoseconds = configChangeDebounceNanoseconds
        self.maxDebounceDelayNanoseconds = max(configChangeDebounceNanoseconds, maxDebounceDelayNanoseconds)
        self.maxRebuildsInWindow = max(1, maxRebuildsInWindow)
        self.rebuildWindowSeconds = max(0.01, rebuildWindowSeconds)
        self.now = now
        self.hostTimeNow = hostTimeNow
        self.maxReliableHostTimeAge = max(1, maxReliableHostTimeAge)
    }

    deinit {
        _ = captureQueue.deactivate()
        _ = playbackQueue.flush()
        backendBox.takeAllAndStop()
    }

    /// Starts audio capture (input-only for dictation; full duplex with AEC for Live).
    /// - Parameter voiceProcessing: `false` for input-only dictation, `true` for Live AEC via AVAudioEngine voice processing.
    public func start(voiceProcessing: Bool) throws {
        if isRunning {
            stop()
        }

        let token = captureQueue.activateNewToken()
        let sessionGeneration = activeSessionGeneration &+ 1
        let engineToken = activeEngineToken &+ 1
        activeSessionGeneration = sessionGeneration
        activeEngineToken = engineToken
        activeTapGeneration = token.generation
        activeInputEpoch = token.inputEpoch
        activeVoiceProcessing = voiceProcessing
        isInputMuted = false
        isInputFinished = false
        clearPendingDrain()
        isRebuildPending = false
        debounceStartedAt = nil
        rebuildTimestamps.removeAll(keepingCapacity: true)
        _ = playbackQueue.flush()

        do {
            try configureAndStartBackend(
                voiceProcessing: voiceProcessing,
                sessionGeneration: sessionGeneration,
                engineToken: engineToken,
                tapGeneration: token.generation
            )
            isRunning = true
        } catch {
            // Leave zero active hardware, observers, or queued audio on startup failure.
            isRunning = false
            isInputMuted = false
            isInputFinished = false
            clearPendingDrain()
            isRebuildPending = false
            debounceStartedAt = nil
            let deactivated = captureQueue.deactivateToken()
            activeTapGeneration = deactivated.generation
            activeInputEpoch = deactivated.inputEpoch
            _ = playbackQueue.flush()
            backendBox.takeAllAndStop()
            playbackConverter = nil
            throw error
        }
    }

    /// Mutes or unmutes microphone capture while keeping playback available.
    /// Muting immediately purges queued input and fences any in-flight tap conversion.
    /// Unmuting arms a host-time fence (`AVAudioTime.hostTime` when reliable, otherwise skipping
    /// the next buffer) so tap callbacks spanning unmute never leak muted audio.
    public func setInputMuted(_ muted: Bool) {
        guard isRunning, !isInputFinished else { return }
        guard isInputMuted != muted else { return }

        isInputMuted = muted
        clearPendingDrain()

        let unmuteHostTime: UInt64 = muted ? 0 : hostTimeNow()
        if let token = captureQueue.setMuted(muted, unmuteHostTime: unmuteHostTime) {
            activeTapGeneration = token.generation
            activeInputEpoch = token.inputEpoch
        }
    }

    /// Atomically revokes microphone capture and synchronously drains already-queued unmuted PCM
    /// for inclusion before `stop()`, without delaying to capture new audio and with no late replays.
    public func finishInput() -> Data {
        guard isRunning, !isInputFinished else {
            return Data()
        }

        let pendingBeforeFinish: [Data]
        if !isInputMuted {
            pendingBeforeFinish = takePendingDrainRemainder()
        } else {
            clearPendingDrain()
            pendingBeforeFinish = []
        }

        let result = captureQueue.finishAndDrain()
        activeTapGeneration = result.generation
        activeInputEpoch = result.inputEpoch
        isInputFinished = true
        isInputMuted = false
        isRebuildPending = false
        debounceStartedAt = nil
        backendBox.cancelRebuildTask()

        if let backend = backendBox.backend {
            backend.removeInputTap()
        }

        let totalBytes = pendingBeforeFinish.reduce(0) { $0 + $1.count }
            + result.chunks.reduce(0) { $0 + $1.count }
        guard totalBytes > 0 else {
            return Data()
        }

        var combined = Data(capacity: totalBytes)
        for chunk in pendingBeforeFinish {
            combined.append(chunk)
        }
        for chunk in result.chunks {
            combined.append(chunk)
        }
        return combined
    }

    /// Enqueues 24 kHz mono 16-bit little-endian PCM data for playback (Live voice-processing sessions only).
    public func play(_ pcm: Data) {
        guard isRunning,
              activeVoiceProcessing,
              !isRebuildPending,
              !pcm.isEmpty,
              let backend = backendBox.backend,
              backend.isRunning,
              backend.hasPlaybackGraph,
              let playbackConverter,
              let buffer = playbackConverter.makeBuffer(from: pcm)
        else {
            return
        }

        let alignedByteCount = (pcm.count / AudioFormatSpec.bytesPerSample) * AudioFormatSpec.bytesPerSample
        let generation = playbackQueue.enqueue(buffer, byteCount: alignedByteCount)
        pumpPlaybackQueue(forGeneration: generation)
    }

    /// Immediately stops and clears queued/playing audio without stopping microphone capture.
    public func flushPlayback() {
        _ = playbackQueue.flush()
        guard let backend = backendBox.backend, backend.hasPlaybackGraph else { return }
        backend.stopPlayer()
        if isRunning && !isRebuildPending && backend.isRunning {
            backend.startPlayerIfNeeded()
        }
    }

    /// Immediately revokes capture/playback generations, purges all queues, and stops the audio engine.
    public func stop() {
        isRunning = false
        isInputMuted = false
        isInputFinished = false
        clearPendingDrain()
        isRebuildPending = false
        debounceStartedAt = nil
        rebuildTimestamps.removeAll(keepingCapacity: false)
        activeSessionGeneration &+= 1
        activeEngineToken &+= 1
        let deactivated = captureQueue.deactivateToken()
        activeTapGeneration = deactivated.generation
        activeInputEpoch = deactivated.inputEpoch
        _ = playbackQueue.flush()
        backendBox.takeAllAndStop()
        playbackConverter = nil
    }

    // MARK: - Internal helpers (exposed internally for deterministic tests)

    var droppedCaptureChunkCount: Int {
        captureQueue.droppedChunkCount
    }

    var droppedPlaybackBufferCount: Int {
        playbackQueue.droppedBufferCount
    }

    var inFlightPlaybackCount: Int {
        playbackQueue.inFlightCount
    }

    var queuedPlaybackCount: Int {
        playbackQueue.queuedBufferCount
    }

    var isActive: Bool {
        isRunning
    }

    private func configureAndStartBackend(
        voiceProcessing: Bool,
        sessionGeneration: UInt64,
        engineToken: UInt64,
        tapGeneration: UInt64
    ) throws {
        let backend = backendFactory()
        do {
            try backend.configure(voiceProcessing: voiceProcessing)

            let inputConverter = try InputPCMConverter(sourceFormat: backend.inputFormat)
            let playbackConverter: PlaybackPCMConverter?
            if voiceProcessing && backend.hasPlaybackGraph {
                playbackConverter = try PlaybackPCMConverter(targetFormat: AudioFormatSpec.makePlaybackFormat())
            } else {
                playbackConverter = nil
            }

            backend.onConfigurationChange = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleConfigurationChange(
                        forSessionGeneration: sessionGeneration,
                        engineToken: engineToken
                    )
                }
            }

            let queue = self.captureQueue
            let hostTimeNow = self.hostTimeNow
            let maxReliableHostTimeAge = self.maxReliableHostTimeAge
            let tapFrames = AudioFormatSpec.preferredTapBufferFrames(for: backend.inputFormat.sampleRate)
            try backend.installInputTap(bufferSize: tapFrames, format: nil) { [weak self] buffer, when in
                guard buffer.frameLength > 0 else { return }
                let bufferStartHostTime: UInt64? = when.isHostTimeValid ? when.hostTime : nil
                // Cheap real-time-safe tap path: check generation, mute, and unmute fence before converting.
                guard let inputEpoch = queue.beginCapture(
                    forGeneration: tapGeneration,
                    bufferStartHostTime: bufferStartHostTime,
                    nowHostTime: hostTimeNow(),
                    maxReliableHostTimeAge: maxReliableHostTimeAge
                ) else {
                    return
                }
                guard let pcmData = inputConverter.convert(buffer), !pcmData.isEmpty else { return }
                if queue.enqueue(pcmData, forGeneration: tapGeneration, inputEpoch: inputEpoch) {
                    Task { @MainActor [weak self] in
                        self?.drainCaptureQueue(
                            sessionGeneration: sessionGeneration,
                            tapGeneration: tapGeneration,
                            inputEpoch: inputEpoch
                        )
                    }
                }
            }

            try backend.prepareAndStart()

            self.playbackConverter = playbackConverter
            self.backendBox.backend = backend
        } catch {
            backend.onConfigurationChange = nil
            backend.stopEngine()
            throw error
        }
    }

    private func drainCaptureQueue(
        sessionGeneration: UInt64,
        tapGeneration: UInt64,
        inputEpoch: UInt64
    ) {
        guard isRunning,
              !isInputMuted,
              !isInputFinished,
              activeSessionGeneration == sessionGeneration,
              activeTapGeneration == tapGeneration,
              activeInputEpoch == inputEpoch
        else {
            return
        }

        let chunks = captureQueue.drain(forGeneration: tapGeneration, inputEpoch: inputEpoch)
        if !chunks.isEmpty {
            pendingDrainChunks.append(contentsOf: chunks)
        }

        while !pendingDrainChunks.isEmpty {
            guard isRunning,
                  !isInputMuted,
                  !isInputFinished,
                  activeSessionGeneration == sessionGeneration,
                  activeTapGeneration == tapGeneration,
                  activeInputEpoch == inputEpoch
            else {
                clearPendingDrain()
                return
            }

            let slice = popNextDeliverySlice()
            if !slice.isEmpty {
                onPCM?(slice)
            }
        }
    }

    private func popNextDeliverySlice() -> Data {
        guard !pendingDrainChunks.isEmpty else { return Data() }
        let chunk = pendingDrainChunks[0]
        if pendingDrainOffset == 0 && chunk.count <= deliveryChunkBytes {
            pendingDrainChunks.removeFirst()
            return chunk
        }

        let remaining = chunk.count - pendingDrainOffset
        if remaining <= 0 {
            pendingDrainChunks.removeFirst()
            pendingDrainOffset = 0
            return Data()
        }

        let sliceLength = min(remaining, deliveryChunkBytes)
        let start = pendingDrainOffset
        let end = start + sliceLength
        let base = chunk.startIndex
        let slice = Data(chunk[(base + start)..<(base + end)])
        if end >= chunk.count {
            pendingDrainChunks.removeFirst()
            pendingDrainOffset = 0
        } else {
            pendingDrainOffset = end
        }
        return slice
    }

    private func takePendingDrainRemainder() -> [Data] {
        guard !pendingDrainChunks.isEmpty else {
            pendingDrainOffset = 0
            return []
        }
        var out: [Data] = []
        out.reserveCapacity(pendingDrainChunks.count)
        for (idx, chunk) in pendingDrainChunks.enumerated() {
            if idx == 0 && pendingDrainOffset > 0 {
                if pendingDrainOffset < chunk.count {
                    let base = chunk.startIndex
                    out.append(Data(chunk[(base + pendingDrainOffset)..<chunk.endIndex]))
                }
            } else if !chunk.isEmpty {
                out.append(chunk)
            }
        }
        clearPendingDrain()
        return out
    }

    private func clearPendingDrain() {
        pendingDrainChunks.removeAll(keepingCapacity: false)
        pendingDrainOffset = 0
    }

    private func pumpPlaybackQueue(forGeneration generation: UInt64) {
        playbackQueue.clearPumpScheduled(forGeneration: generation)
        while isRunning,
              activeVoiceProcessing,
              !isRebuildPending,
              playbackQueue.currentGeneration == generation,
              let activeBackend = backendBox.backend,
              activeBackend.isRunning,
              activeBackend.hasPlaybackGraph,
              let nextBuffer = playbackQueue.popNextReady(forGeneration: generation)
        {
            if !scheduleOnBackend(nextBuffer, generation: generation, backend: activeBackend) {
                break
            }
        }
    }

    @discardableResult
    private func scheduleOnBackend(
        _ buffer: AVAudioPCMBuffer,
        generation: UInt64,
        backend: AudioEngineBackend
    ) -> Bool {
        let playbackQueue = self.playbackQueue
        let completed = OSAllocatedUnfairLock(initialState: false)

        let scheduled = backend.schedulePlaybackBuffer(buffer) { [weak self] in
            let shouldComplete = completed.withLock { alreadyCompleted -> Bool in
                if alreadyCompleted { return false }
                alreadyCompleted = true
                return true
            }
            guard shouldComplete else { return }
            if playbackQueue.completeInFlight(forGeneration: generation) {
                Task { @MainActor [weak self] in
                    self?.pumpPlaybackQueue(forGeneration: generation)
                }
            }
        }

        if !scheduled {
            let shouldRelease = completed.withLock { alreadyCompleted -> Bool in
                if alreadyCompleted { return false }
                alreadyCompleted = true
                return true
            }
            if shouldRelease {
                playbackQueue.releaseInFlightWithoutPump(forGeneration: generation)
            }
        }
        return scheduled
    }

    private func handleConfigurationChange(forSessionGeneration sessionGeneration: UInt64, engineToken: UInt64) {
        guard isRunning,
              !isInputFinished,
              activeSessionGeneration == sessionGeneration,
              activeEngineToken == engineToken
        else {
            return
        }

        let currentTime = now()
        if !isRebuildPending {
            isRebuildPending = true
            debounceStartedAt = currentTime
            clearPendingDrain()

            // Immediately silence capture and playback on the disrupted route while debouncing.
            if let rotated = captureQueue.rotateTokenForRebuild() {
                activeTapGeneration = rotated.generation
                activeInputEpoch = rotated.inputEpoch
            }
            _ = playbackQueue.flush()
            if let backend = backendBox.backend {
                backend.removeInputTap()
                if backend.hasPlaybackGraph {
                    backend.stopPlayer()
                }
            }
        }

        let startedAt = debounceStartedAt ?? currentTime
        let elapsedNanoseconds = UInt64(max(0.0, currentTime - startedAt) * 1_000_000_000.0)
        let remainingCap = maxDebounceDelayNanoseconds > elapsedNanoseconds
            ? maxDebounceDelayNanoseconds - elapsedNanoseconds
            : 0
        let delayNanoseconds = min(configChangeDebounceNanoseconds, remainingCap)

        let task = Task { @MainActor [weak self] in
            if delayNanoseconds > 0 {
                do {
                    try await Task.sleep(nanoseconds: delayNanoseconds)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            self?.performDebouncedRebuild(
                forSessionGeneration: sessionGeneration,
                engineToken: engineToken
            )
        }
        backendBox.setRebuildTask(task)
    }

    private func performDebouncedRebuild(forSessionGeneration sessionGeneration: UInt64, engineToken: UInt64) {
        guard isRunning,
              activeSessionGeneration == sessionGeneration,
              activeEngineToken == engineToken
        else {
            return
        }

        backendBox.clearRebuildTask()
        isRebuildPending = false
        debounceStartedAt = nil

        let currentTime = now()
        let windowCutoff = currentTime - rebuildWindowSeconds
        rebuildTimestamps.removeAll { $0 < windowCutoff }
        guard rebuildTimestamps.count < maxRebuildsInWindow else {
            stop()
            onFailure?("Audio route kept changing and could not stabilize.")
            return
        }
        rebuildTimestamps.append(currentTime)

        guard !isInputFinished,
              let newToken = captureQueue.rotateTokenForRebuild()
        else {
            return
        }
        let newEngineToken = activeEngineToken &+ 1
        activeEngineToken = newEngineToken
        activeTapGeneration = newToken.generation
        activeInputEpoch = newToken.inputEpoch
        clearPendingDrain()
        _ = playbackQueue.flush()
        backendBox.takeBackendAndStop()

        do {
            try configureAndStartBackend(
                voiceProcessing: activeVoiceProcessing,
                sessionGeneration: sessionGeneration,
                engineToken: newEngineToken,
                tapGeneration: newToken.generation
            )
        } catch {
            // Never silently continue without AEC or with a broken audio route.
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            stop()
            onFailure?("Audio route change failed: \(reason)")
        }
    }
}
