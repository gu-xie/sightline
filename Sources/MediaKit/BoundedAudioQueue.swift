@preconcurrency import AVFoundation
import Foundation
import os

/// Thread-safe, generation-gated, bounded FIFO queue for captured PCM chunks.
/// Drops the oldest chunks when full so capture latency stays bounded.
final class BoundedCaptureQueue: Sendable {
    struct CaptureToken: Equatable, Sendable {
        let generation: UInt64
        let inputEpoch: UInt64
    }

    struct FinishResult: Sendable {
        let wasActive: Bool
        let generation: UInt64
        let inputEpoch: UInt64
        let chunks: [Data]
    }

    private struct UnmuteFence {
        /// Reliable buffers with `startHostTime <= unmuteHostTime` are rejected for the unmuted epoch.
        let unmuteHostTime: UInt64
        /// When host time is unreliable right after unmute, skip one buffer and clear this flag.
        var skipNextUnreliableBuffer: Bool
    }

    private struct State {
        var isActive: Bool = false
        var isMuted: Bool = false
        var unmuteFence: UnmuteFence?
        var generation: UInt64 = 0
        var inputEpoch: UInt64 = 0
        var chunks: [Data] = []
        var totalBytes: Int = 0
        var drainScheduled: Bool = false
        var droppedChunkCount: Int = 0
    }

    let maxBytes: Int
    let maxChunks: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        maxBytes: Int = AudioFormatSpec.defaultCaptureMaxBytes,
        maxChunks: Int = AudioFormatSpec.defaultCaptureMaxChunks
    ) {
        let alignedBytes = max(AudioFormatSpec.bytesPerSample, maxBytes & ~1)
        self.maxBytes = alignedBytes
        self.maxChunks = max(1, maxChunks)
    }

    @discardableResult
    func activateNewGeneration() -> UInt64 {
        activateNewToken().generation
    }

    func activateNewToken() -> CaptureToken {
        state.withLock { state in
            state.generation &+= 1
            state.inputEpoch &+= 1
            state.isActive = true
            state.isMuted = false
            state.unmuteFence = nil
            state.chunks.removeAll(keepingCapacity: true)
            state.totalBytes = 0
            state.drainScheduled = false
            return CaptureToken(generation: state.generation, inputEpoch: state.inputEpoch)
        }
    }

    @discardableResult
    func deactivate() -> UInt64 {
        deactivateToken().generation
    }

    func deactivateToken() -> CaptureToken {
        state.withLock { state in
            state.isActive = false
            state.isMuted = false
            state.unmuteFence = nil
            state.generation &+= 1
            state.inputEpoch &+= 1
            state.chunks.removeAll(keepingCapacity: false)
            state.totalBytes = 0
            state.drainScheduled = false
            return CaptureToken(generation: state.generation, inputEpoch: state.inputEpoch)
        }
    }

    /// Atomically revokes capture input and returns any queued unmuted PCM chunks in FIFO order.
    func finishAndDrain() -> FinishResult {
        state.withLock { state in
            let wasActive = state.isActive
            let drained = (state.isActive && !state.isMuted) ? state.chunks : []
            state.isActive = false
            state.isMuted = false
            state.unmuteFence = nil
            state.generation &+= 1
            state.inputEpoch &+= 1
            state.chunks.removeAll(keepingCapacity: false)
            state.totalBytes = 0
            state.drainScheduled = false
            return FinishResult(
                wasActive: wasActive,
                generation: state.generation,
                inputEpoch: state.inputEpoch,
                chunks: drained
            )
        }
    }

    /// Purges queued audio while keeping the current session active and preserving mute state
    /// (e.g., across a route rebuild), returning a fresh generation token for the rebuilt tap.
    func rotateGenerationForRebuild() -> UInt64? {
        rotateTokenForRebuild()?.generation
    }

    func rotateTokenForRebuild() -> CaptureToken? {
        state.withLock { state in
            guard state.isActive else { return nil }
            state.generation &+= 1
            state.inputEpoch &+= 1
            state.chunks.removeAll(keepingCapacity: true)
            state.totalBytes = 0
            state.drainScheduled = false
            return CaptureToken(generation: state.generation, inputEpoch: state.inputEpoch)
        }
    }

    /// Updates mute state for an active session.
    /// Muting immediately purges queued chunks and advances `inputEpoch` to fence in-flight taps and pending drains.
    /// Unmuting advances `inputEpoch` and arms a fence at `unmuteHostTime` to drop buffers spanning unmute.
    @discardableResult
    func setMuted(_ muted: Bool, unmuteHostTime: UInt64 = 0) -> CaptureToken? {
        state.withLock { state in
            guard state.isActive else { return nil }
            if muted {
                guard !state.isMuted else {
                    return CaptureToken(generation: state.generation, inputEpoch: state.inputEpoch)
                }
                state.isMuted = true
                state.unmuteFence = nil
                state.inputEpoch &+= 1
                state.chunks.removeAll(keepingCapacity: true)
                state.totalBytes = 0
                state.drainScheduled = false
                return CaptureToken(generation: state.generation, inputEpoch: state.inputEpoch)
            } else {
                guard state.isMuted else {
                    return CaptureToken(generation: state.generation, inputEpoch: state.inputEpoch)
                }
                state.isMuted = false
                state.unmuteFence = UnmuteFence(
                    unmuteHostTime: unmuteHostTime,
                    skipNextUnreliableBuffer: true
                )
                state.inputEpoch &+= 1
                state.chunks.removeAll(keepingCapacity: true)
                state.totalBytes = 0
                state.drainScheduled = false
                return CaptureToken(generation: state.generation, inputEpoch: state.inputEpoch)
            }
        }
    }

    func isGenerationActive(_ generation: UInt64) -> Bool {
        state.withLock { state in
            state.isActive && state.generation == generation
        }
    }

    /// Checks whether a tap callback for `generation` may convert and enqueue a non-empty buffer.
    /// Evaluates mute state and any post-unmute host-time fence atomically.
    /// Returns the active `inputEpoch` to pass to `enqueue`, or `nil` if the buffer must be dropped.
    func beginCapture(
        forGeneration generation: UInt64,
        bufferStartHostTime: UInt64?,
        nowHostTime: UInt64,
        maxReliableHostTimeAge: UInt64
    ) -> UInt64? {
        state.withLock { state in
            guard state.isActive, state.generation == generation, !state.isMuted else {
                return nil
            }

            if var fence = state.unmuteFence {
                let isTimestampReliable: Bool
                if let startHostTime = bufferStartHostTime,
                   fence.unmuteHostTime > 0,
                   nowHostTime >= fence.unmuteHostTime,
                   startHostTime > 0,
                   startHostTime <= nowHostTime,
                   (nowHostTime - startHostTime) <= maxReliableHostTimeAge
                {
                    isTimestampReliable = true
                } else {
                    isTimestampReliable = false
                }

                if isTimestampReliable {
                    guard let startHostTime = bufferStartHostTime, startHostTime > fence.unmuteHostTime else {
                        return nil
                    }
                    if fence.skipNextUnreliableBuffer {
                        fence.skipNextUnreliableBuffer = false
                        state.unmuteFence = fence
                    }
                } else if fence.skipNextUnreliableBuffer {
                    fence.skipNextUnreliableBuffer = false
                    state.unmuteFence = fence
                    return nil
                }
            }

            return state.inputEpoch
        }
    }

    /// Enqueues a converted PCM chunk for the given generation (and optional input epoch).
    /// Returns `true` when the caller should schedule a coalesced drain on the consumer actor.
    func enqueue(_ chunk: Data, forGeneration generation: UInt64, inputEpoch: UInt64? = nil) -> Bool {
        let alignedCount = chunk.count & ~1
        guard alignedCount > 0 else { return false }

        return state.withLock { state in
            guard state.isActive,
                  state.generation == generation,
                  !state.isMuted,
                  inputEpoch == nil || state.inputEpoch == inputEpoch
            else {
                return false
            }

            var payload = alignedCount == chunk.count ? chunk : Data(chunk.prefix(alignedCount))
            if payload.count > maxBytes {
                // Keep the freshest tail, preserving 16-bit sample alignment.
                let dropPrefix = (payload.count - maxBytes) & ~1
                payload = Data(payload.dropFirst(dropPrefix))
                state.droppedChunkCount += 1
            }

            while !state.chunks.isEmpty
                && (state.chunks.count >= maxChunks || state.totalBytes + payload.count > maxBytes)
            {
                let removed = state.chunks.removeFirst()
                state.totalBytes -= removed.count
                state.droppedChunkCount += 1
            }

            state.chunks.append(payload)
            state.totalBytes += payload.count

            if !state.drainScheduled {
                state.drainScheduled = true
                return true
            }
            return false
        }
    }

    func drain(forGeneration generation: UInt64, inputEpoch: UInt64? = nil) -> [Data] {
        state.withLock { state in
            guard state.isActive,
                  state.generation == generation,
                  !state.isMuted,
                  inputEpoch == nil || state.inputEpoch == inputEpoch
            else {
                return []
            }
            state.drainScheduled = false
            let out = state.chunks
            state.chunks.removeAll(keepingCapacity: true)
            state.totalBytes = 0
            return out
        }
    }

    var isMuted: Bool {
        state.withLock { $0.isMuted }
    }

    var hasActiveUnmuteFence: Bool {
        state.withLock { $0.unmuteFence?.skipNextUnreliableBuffer == true }
    }

    var droppedChunkCount: Int {
        state.withLock { $0.droppedChunkCount }
    }

    var queuedBytes: Int {
        state.withLock { $0.totalBytes }
    }

    var queuedChunkCount: Int {
        state.withLock { $0.chunks.count }
    }
}

/// Thread-safe, generation-gated, bounded playback buffer queue with in-flight scheduling limit.
final class BoundedPlaybackQueue: @unchecked Sendable {
    private struct Item {
        let buffer: AVAudioPCMBuffer
        let byteCount: Int
    }

    private struct State {
        var generation: UInt64 = 0
        var items: [Item] = []
        var queuedBytes: Int = 0
        var inFlightCount: Int = 0
        var pumpScheduled: Bool = false
        var droppedBufferCount: Int = 0
    }

    let maxBytes: Int
    let maxBuffers: Int
    let maxInFlight: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        maxBytes: Int = AudioFormatSpec.defaultPlaybackMaxBytes,
        maxBuffers: Int = AudioFormatSpec.defaultPlaybackMaxBuffers,
        maxInFlight: Int = AudioFormatSpec.defaultMaxInFlightPlaybackBuffers
    ) {
        self.maxBytes = max(AudioFormatSpec.bytesPerSample, maxBytes)
        self.maxBuffers = max(1, maxBuffers)
        self.maxInFlight = max(1, maxInFlight)
    }

    @discardableResult
    func flush() -> UInt64 {
        state.withLock { state in
            state.generation &+= 1
            state.items.removeAll(keepingCapacity: false)
            state.queuedBytes = 0
            state.inFlightCount = 0
            state.pumpScheduled = false
            return state.generation
        }
    }

    /// Enqueues a playback buffer without claiming an in-flight slot yet.
    /// Drops oldest queued items when bounded limits would be exceeded.
    func enqueue(_ buffer: AVAudioPCMBuffer, byteCount: Int) -> UInt64 {
        state.withLock { state in
            while !state.items.isEmpty
                && (state.items.count >= maxBuffers || state.queuedBytes + byteCount > maxBytes)
            {
                let dropped = state.items.removeFirst()
                state.queuedBytes -= dropped.byteCount
                state.droppedBufferCount += 1
            }

            state.items.append(Item(buffer: buffer, byteCount: byteCount))
            state.queuedBytes += byteCount
            return state.generation
        }
    }

    /// Pops the next queued buffer and claims one in-flight slot if `generation` is active and capacity allows.
    func popNextReady(forGeneration generation: UInt64) -> AVAudioPCMBuffer? {
        state.withLock { state in
            guard state.generation == generation,
                  state.inFlightCount < maxInFlight,
                  !state.items.isEmpty
            else {
                return nil
            }
            let next = state.items.removeFirst()
            state.queuedBytes -= next.byteCount
            state.inFlightCount += 1
            return next.buffer
        }
    }

    /// Releases one in-flight slot for `generation` without claiming a replacement slot.
    /// Returns `true` when the caller should schedule a coalesced MainActor pump for remaining queued items.
    func completeInFlight(forGeneration generation: UInt64) -> Bool {
        state.withLock { state in
            guard state.generation == generation else {
                return false
            }
            if state.inFlightCount > 0 {
                state.inFlightCount -= 1
            }
            guard state.inFlightCount < maxInFlight,
                  !state.items.isEmpty,
                  !state.pumpScheduled
            else {
                return false
            }
            state.pumpScheduled = true
            return true
        }
    }

    /// Releases one in-flight slot immediately when scheduling on the backend fails.
    func releaseInFlightWithoutPump(forGeneration generation: UInt64) {
        state.withLock { state in
            guard state.generation == generation else { return }
            if state.inFlightCount > 0 {
                state.inFlightCount -= 1
            }
        }
    }

    func clearPumpScheduled(forGeneration generation: UInt64) {
        state.withLock { state in
            guard state.generation == generation else { return }
            state.pumpScheduled = false
        }
    }

    var currentGeneration: UInt64 {
        state.withLock { $0.generation }
    }

    var droppedBufferCount: Int {
        state.withLock { $0.droppedBufferCount }
    }

    var queuedBufferCount: Int {
        state.withLock { $0.items.count }
    }

    var inFlightCount: Int {
        state.withLock { $0.inFlightCount }
    }
}
