import Foundation
import os

/// Generation-gated single-frame latest-wins slot.
/// Guarantees at most one pending video frame and zero stale or wrong-window frames.
final class BoundedFrameSlot: Sendable {
    struct Frame: Sendable {
        let data: Data
        let width: Int
        let height: Int
    }

    private struct State {
        var isActive: Bool = false
        var generation: UInt64 = 0
        var windowID: UInt32 = 0
        var pendingFrame: Frame?
        var drainScheduled: Bool = false
        var droppedFrameCount: Int = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func activate(generation: UInt64, windowID: UInt32) {
        state.withLock { state in
            state.isActive = true
            state.generation = generation
            state.windowID = windowID
            state.pendingFrame = nil
            state.drainScheduled = false
        }
    }

    func deactivate() {
        state.withLock { state in
            state.isActive = false
            state.generation &+= 1
            state.windowID = 0
            state.pendingFrame = nil
            state.drainScheduled = false
        }
    }

    /// Stores the latest frame if and only if both generation and window ID match the active capture.
    /// Supersedes any unconsumed older frame rather than queuing unbounded frames.
    /// Returns `true` when the caller should schedule a coalesced MainActor drain.
    func store(
        data: Data,
        width: Int,
        height: Int,
        generation: UInt64,
        windowID: UInt32
    ) -> Bool {
        state.withLock { state in
            guard state.isActive,
                  state.generation == generation,
                  state.windowID == windowID
            else {
                return false
            }
            if state.pendingFrame != nil {
                state.droppedFrameCount += 1
            }
            state.pendingFrame = Frame(data: data, width: width, height: height)
            if !state.drainScheduled {
                state.drainScheduled = true
                return true
            }
            return false
        }
    }

    func take(forGeneration generation: UInt64, windowID: UInt32) -> Frame? {
        state.withLock { state in
            state.drainScheduled = false
            guard state.isActive,
                  state.generation == generation,
                  state.windowID == windowID
            else {
                state.pendingFrame = nil
                return nil
            }
            let frame = state.pendingFrame
            state.pendingFrame = nil
            return frame
        }
    }

    var droppedFrameCount: Int {
        state.withLock { $0.droppedFrameCount }
    }
}
