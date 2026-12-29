import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
@preconcurrency import ScreenCaptureKit
import XCTest
@testable import MediaKit

private final class MockCaptureStreamSession: CaptureStreamSession, @unchecked Sendable {
    private struct State {
        var startCalls: Int = 0
        var stopCalls: Int = 0
        var startGate: CheckedContinuation<Void, Error>?
        var pendingStartAction: Result<Void, Error>?
    }

    let windowID: UInt32
    let fps: Double
    let onEvent: @Sendable (CaptureStreamEvent) -> Void
    var suspendStart: Bool
    var emitStoppedEventOnStop: Bool
    var startError: Error?

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        windowID: UInt32,
        fps: Double,
        suspendStart: Bool = false,
        emitStoppedEventOnStop: Bool = false,
        startError: Error? = nil,
        onEvent: @escaping @Sendable (CaptureStreamEvent) -> Void
    ) {
        self.windowID = windowID
        self.fps = fps
        self.suspendStart = suspendStart
        self.emitStoppedEventOnStop = emitStoppedEventOnStop
        self.startError = startError
        self.onEvent = onEvent
    }

    var startCallCount: Int { state.withLock { $0.startCalls } }
    var stopCallCount: Int { state.withLock { $0.stopCalls } }

    func startCapture() async throws {
        state.withLock { $0.startCalls += 1 }
        if let startError {
            throw startError
        }
        if suspendStart {
            try await withCheckedThrowingContinuation { continuation in
                let immediate = state.withLock { state -> Result<Void, Error>? in
                    if let action = state.pendingStartAction {
                        state.pendingStartAction = nil
                        return action
                    }
                    state.startGate = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        }
    }

    func resumeSuspendedStart(with result: Result<Void, Error> = .success(())) {
        let gate = state.withLock { state -> CheckedContinuation<Void, Error>? in
            if let cont = state.startGate {
                state.startGate = nil
                return cont
            }
            state.pendingStartAction = result
            return nil
        }
        gate?.resume(with: result)
    }

    func stopCapture() async throws {
        state.withLock { $0.stopCalls += 1 }
        if emitStoppedEventOnStop {
            onEvent(.error(message: "Stream stopped", isPermissionError: false))
        }
    }

    func emit(_ event: CaptureStreamEvent) {
        onEvent(event)
    }
}

private final class MockWindowCaptureBackend: WindowCaptureBackend, @unchecked Sendable {
    private struct State {
        var permissionGranted: Bool = true
        var currentPID: pid_t = 9_999
        var currentBundleID: String? = "com.sightline.app"
        var windows: [ShareableWindowInfo] = []
        var livenessByWindowID: [UInt32: WindowLiveness] = [:]
        var customLivenessProvider: (@Sendable (UInt32, pid_t?) -> WindowLiveness)?
        var createdSessions: [MockCaptureStreamSession] = []
        var suspendNextList: Bool = false
        var listGate: CheckedContinuation<[ShareableWindowInfo], Error>?
        var suspendNextStart: Bool = false
        var emitStoppedEventOnStop: Bool = false
        var nextStartError: Error?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var permissionGranted: Bool {
        get { state.withLock { $0.permissionGranted } }
        set { state.withLock { $0.permissionGranted = newValue } }
    }

    var currentPID: pid_t {
        get { state.withLock { $0.currentPID } }
        set { state.withLock { $0.currentPID = newValue } }
    }

    var currentBundleID: String? {
        get { state.withLock { $0.currentBundleID } }
        set { state.withLock { $0.currentBundleID = newValue } }
    }

    var windows: [ShareableWindowInfo] {
        get { state.withLock { $0.windows } }
        set { state.withLock { $0.windows = newValue } }
    }

    var suspendNextList: Bool {
        get { state.withLock { $0.suspendNextList } }
        set { state.withLock { $0.suspendNextList = newValue } }
    }

    var suspendNextStart: Bool {
        get { state.withLock { $0.suspendNextStart } }
        set { state.withLock { $0.suspendNextStart = newValue } }
    }

    var emitStoppedEventOnStop: Bool {
        get { state.withLock { $0.emitStoppedEventOnStop } }
        set { state.withLock { $0.emitStoppedEventOnStop = newValue } }
    }

    var nextStartError: Error? {
        get { state.withLock { $0.nextStartError } }
        set { state.withLock { $0.nextStartError = newValue } }
    }

    var createdSessions: [MockCaptureStreamSession] {
        state.withLock { $0.createdSessions }
    }

    func setLiveness(_ liveness: WindowLiveness, for windowID: UInt32) {
        state.withLock { $0.livenessByWindowID[windowID] = liveness }
    }

    func setCustomLivenessProvider(_ provider: (@Sendable (UInt32, pid_t?) -> WindowLiveness)?) {
        state.withLock { $0.customLivenessProvider = provider }
    }

    func resumeSuspendedList() {
        let (gate, windows) = state.withLock { state -> (CheckedContinuation<[ShareableWindowInfo], Error>?, [ShareableWindowInfo]) in
            let g = state.listGate
            state.listGate = nil
            return (g, state.windows)
        }
        gate?.resume(returning: windows)
    }

    func hasPermission() -> Bool {
        state.withLock { $0.permissionGranted }
    }

    func currentProcessID() -> pid_t {
        state.withLock { $0.currentPID }
    }

    func currentBundleIdentifier() -> String? {
        state.withLock { $0.currentBundleID }
    }

    func listShareableWindows() async throws -> [ShareableWindowInfo] {
        let shouldSuspend = state.withLock { state -> Bool in
            if state.suspendNextList {
                state.suspendNextList = false
                return true
            }
            return false
        }
        if shouldSuspend {
            return try await withCheckedThrowingContinuation { continuation in
                state.withLock { $0.listGate = continuation }
            }
        }
        return state.withLock { $0.windows }
    }

    func checkWindowLiveness(windowID: UInt32, expectedOwnerPID: pid_t?) -> WindowLiveness {
        let provider = state.withLock { $0.customLivenessProvider }
        if let provider {
            return provider(windowID, expectedOwnerPID)
        }
        return state.withLock { $0.livenessByWindowID[windowID] ?? .visible }
    }

    func createStream(
        for window: ShareableWindowInfo,
        fps: Double,
        onEvent: @escaping @Sendable (CaptureStreamEvent) -> Void
    ) throws -> any CaptureStreamSession {
        let (suspendStart, emitOnStop, startErr) = state.withLock { state -> (Bool, Bool, Error?) in
            let s = state.suspendNextStart
            state.suspendNextStart = false
            let e = state.nextStartError
            state.nextStartError = nil
            return (s, state.emitStoppedEventOnStop, e)
        }
        let session = MockCaptureStreamSession(
            windowID: window.id,
            fps: fps,
            suspendStart: suspendStart,
            emitStoppedEventOnStop: emitOnStop,
            startError: startErr,
            onEvent: onEvent
        )
        state.withLock { $0.createdSessions.append(session) }
        return session
    }
}

final class NV12PackingAndWindowCaptureTests: XCTestCase {
    // MARK: - Geometry and Real NV12 CVPixelBuffer / CMSampleBuffer Packing

    func testCaptureGeometryCapsTo1280x720PreservingAspectRatioAndEvenDimensions() throws {
        // Retina 16:9 downscaled to 1280x720.
        let r1 = try XCTUnwrap(CaptureGeometry.targetDimensions(contentWidth: 1440, contentHeight: 810, scale: 2))
        XCTAssertEqual(r1.width, 1280)
        XCTAssertEqual(r1.height, 720)

        // 16:10 downscaled by height cap.
        let r2 = try XCTUnwrap(CaptureGeometry.targetDimensions(contentWidth: 1920, contentHeight: 1200, scale: 1))
        XCTAssertEqual(r2.width, 1152)
        XCTAssertEqual(r2.height, 720)

        // Portrait window capped at height 720.
        let r3 = try XCTUnwrap(CaptureGeometry.targetDimensions(contentWidth: 1000, contentHeight: 2000, scale: 1))
        XCTAssertEqual(r3.width, 360)
        XCTAssertEqual(r3.height, 720)

        // Smaller odd window is NOT upscaled and is rounded down to even dimensions.
        let r4 = try XCTUnwrap(CaptureGeometry.targetDimensions(contentWidth: 641, contentHeight: 481, scale: 1))
        XCTAssertEqual(r4.width, 640)
        XCTAssertEqual(r4.height, 480)

        // Invalid dimensions rejected.
        XCTAssertNil(CaptureGeometry.targetDimensions(contentWidth: 0, contentHeight: 500, scale: 1))
        XCTAssertNil(CaptureGeometry.targetDimensions(contentWidth: .nan, contentHeight: 500, scale: 1))
    }

    func testNV12PackerStripsRowStridePaddingForVideoAndFullRangePixelBuffers() throws {
        for pixelFormat in [
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ] {
            let width = 100
            let height = 64
            let pixelBuffer = try makePaddedNV12PixelBuffer(
                width: width,
                height: height,
                pixelFormat: pixelFormat,
                alignment: 128
            )

            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            XCTAssertGreaterThan(yStride, width, "Test pixel buffer must have row padding")
            XCTAssertGreaterThan(uvStride, width, "Test UV plane must have row padding")

            let yBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0))
                .assumingMemoryBound(to: UInt8.self)
            let uvBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1))
                .assumingMemoryBound(to: UInt8.self)

            // Poison entire planes (including padding bytes) with 0xEE, then write deterministic pixels.
            memset(yBase, 0xEE, yStride * height)
            memset(uvBase, 0xEE, uvStride * (height / 2))

            var expected = Data(capacity: width * height * 3 / 2)
            for row in 0..<height {
                for col in 0..<width {
                    let val = UInt8((row * 7 + col * 3) & 0x7F) // never 0xEE
                    yBase[row * yStride + col] = val
                    expected.append(val)
                }
            }
            for row in 0..<(height / 2) {
                for col in 0..<width {
                    let val = UInt8(0x80 | ((row * 5 + col) & 0x5F)) // never 0xEE
                    uvBase[row * uvStride + col] = val
                    expected.append(val)
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let packed = try XCTUnwrap(NV12FramePacker.pack(pixelBuffer))
            XCTAssertEqual(packed.width, width)
            XCTAssertEqual(packed.height, height)
            XCTAssertEqual(packed.data.count, width * height * 3 / 2)
            XCTAssertEqual(packed.data, expected, "Packed NV12 must match exact active pixels with zero stride padding")
            XCTAssertFalse(packed.data.contains(0xEE), "No stride padding poison byte may appear in packed NV12")
        }
    }

    func testNV12PackerRejectsNonNV12AndOversizedBuffers() throws {
        var bgraBuffer: CVPixelBuffer?
        let bgraStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_32BGRA,
            nil,
            &bgraBuffer
        )
        XCTAssertEqual(bgraStatus, kCVReturnSuccess)
        XCTAssertNil(NV12FramePacker.pack(try XCTUnwrap(bgraBuffer)))

        let oversized = try makePaddedNV12PixelBuffer(
            width: 1920,
            height: 1080,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            alignment: 64
        )
        XCTAssertNil(NV12FramePacker.pack(oversized), "Frames exceeding 1280x720 must be rejected")
    }

    func testExtractFrameFromRealCMSampleBufferStatuses() throws {
        let pixelBuffer = try makePaddedNV12PixelBuffer(
            width: 32,
            height: 24,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            alignment: 64
        )

        let completeSample = try makeSampleBuffer(pixelBuffer: pixelBuffer, status: .complete)
        switch NV12FramePacker.extractFrame(from: completeSample) {
        case let .frame(data, width, height):
            XCTAssertEqual(width, 32)
            XCTAssertEqual(height, 24)
            XCTAssertEqual(data.count, 32 * 24 * 3 / 2)
        default:
            XCTFail("Expected .frame for .complete status")
        }

        for (status, expectedName) in [
            (SCFrameStatus.idle, "idle"),
            (SCFrameStatus.blank, "blank"),
            (SCFrameStatus.suspended, "suspended"),
            (SCFrameStatus.stopped, "stopped"),
        ] {
            let sample = try makeSampleBuffer(pixelBuffer: pixelBuffer, status: status)
            let outcome = NV12FramePacker.extractFrame(from: sample)
            switch (status, outcome) {
            case (.idle, .idle), (.blank, .blank), (.suspended, .suspended), (.stopped, .stopped):
                break
            default:
                XCTFail("Expected \(expectedName) outcome, got \(outcome)")
            }
        }
    }

    // MARK: - WindowCapture Policy, Permissions, Minimized/Closed, and Race Tests

    @MainActor
    func testWindowsFilteringExcludesOwnAppOffscreenAndOverlays() async throws {
        let backend = MockWindowCaptureBackend()
        backend.currentPID = 500
        backend.currentBundleID = "com.sightline.app"
        backend.windows = [
            // Own app by PID -> excluded.
            ShareableWindowInfo(id: 1, appName: "Sightline", title: "HUD", owningPID: 500, bundleIdentifier: "other", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 400, height: 300), isOnScreen: true),
            // Own app by bundle ID -> excluded.
            ShareableWindowInfo(id: 2, appName: "Sightline Helper", title: "Settings", owningPID: 501, bundleIdentifier: "com.sightline.app", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 400, height: 300), isOnScreen: true),
            // Minimized / off-screen -> excluded.
            ShareableWindowInfo(id: 3, appName: "Safari", title: "Minimized", owningPID: 600, bundleIdentifier: "com.apple.Safari", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 800, height: 600), isOnScreen: false),
            // Non-zero layer overlay -> excluded.
            ShareableWindowInfo(id: 4, appName: "Spotlight", title: "Overlay", owningPID: 601, bundleIdentifier: "com.apple.Spotlight", windowLayer: 25, frame: CGRect(x: 0, y: 0, width: 500, height: 100), isOnScreen: true),
            // Absent owner PID (0) -> excluded.
            ShareableWindowInfo(id: 5, appName: "System", title: "Ownerless", owningPID: 0, bundleIdentifier: nil, windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 500, height: 300), isOnScreen: true),
            // Ownerless empty appName + nil bundle -> excluded.
            ShareableWindowInfo(id: 6, appName: "", title: "Floating", owningPID: 602, bundleIdentifier: nil, windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 500, height: 300), isOnScreen: true),
            // Valid windows (out of alphabetical order to verify deterministic sort).
            ShareableWindowInfo(id: 10, appName: "Xcode", title: "Sightline", owningPID: 700, bundleIdentifier: "com.apple.dt.Xcode", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 1200, height: 800), isOnScreen: true),
            ShareableWindowInfo(id: 11, appName: "Ghostty", title: "zsh", owningPID: 701, bundleIdentifier: "com.mitchellh.ghostty", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 900, height: 600), isOnScreen: true),
        ]

        let listed = try await WindowCapture.windows(using: backend)
        XCTAssertEqual(listed, [
            CaptureWindow(id: 11, appName: "Ghostty", title: "zsh", owningPID: 701, bundleIdentifier: "com.mitchellh.ghostty"),
            CaptureWindow(id: 10, appName: "Xcode", title: "Sightline", owningPID: 700, bundleIdentifier: "com.apple.dt.Xcode"),
        ])
    }

    @MainActor
    func testPermissionSelfCaptureInvalidFPSAndUnavailableWindowRejections() async throws {
        let backend = MockWindowCaptureBackend()
        backend.currentPID = 500
        backend.windows = [
            ShareableWindowInfo(id: 1, appName: "Sightline", title: "Own", owningPID: 500, bundleIdentifier: "com.sightline.app", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 400, height: 300), isOnScreen: true),
            ShareableWindowInfo(id: 2, appName: "Notes", title: "Minimized", owningPID: 600, bundleIdentifier: "com.apple.Notes", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 600, height: 400), isOnScreen: false),
        ]

        // Permission denied blocks both windows() and start().
        backend.permissionGranted = false
        do {
            _ = try await WindowCapture.windows(using: backend)
            XCTFail("Expected permissionDenied")
        } catch let error as WindowCaptureError {
            XCTAssertEqual(error, .permissionDenied)
        }

        let capture = WindowCapture(backend: backend)
        do {
            try await capture.start(window: CaptureWindow(id: 2, appName: "Notes", title: "Minimized"), fps: 1)
            XCTFail("Expected permissionDenied")
        } catch let error as WindowCaptureError {
            XCTAssertEqual(error, .permissionDenied)
        }

        // Restore permission and test validation rejections.
        backend.permissionGranted = true

        for badFPS in [0.0, -2.0, .nan, .infinity] {
            do {
                try await capture.start(window: CaptureWindow(id: 1, appName: "Sightline", title: "Own"), fps: badFPS)
                XCTFail("Expected invalidFPS for \(badFPS)")
            } catch let error as WindowCaptureError {
                if case .invalidFPS = error {
                    // expected
                } else {
                    XCTFail("Unexpected error: \(error)")
                }
            }
        }

        // Self-capture explicitly forbidden even if caller crafts CaptureWindow manually.
        do {
            try await capture.start(window: CaptureWindow(id: 1, appName: "Sightline", title: "Own"), fps: 1)
            XCTFail("Expected selfCaptureForbidden")
        } catch let error as WindowCaptureError {
            XCTAssertEqual(error, .selfCaptureForbidden)
        }

        // Minimized window cannot be started.
        do {
            try await capture.start(window: CaptureWindow(id: 2, appName: "Notes", title: "Minimized"), fps: 1)
            XCTFail("Expected windowNotShareable")
        } catch let error as WindowCaptureError {
            if case .windowNotShareable = error {
                // expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // Missing window ID.
        do {
            try await capture.start(window: CaptureWindow(id: 999, appName: "Gone", title: "Gone"), fps: 1)
            XCTFail("Expected windowNotFound")
        } catch let error as WindowCaptureError {
            XCTAssertEqual(error, .windowNotFound(999))
        }

        XCTAssertTrue(backend.createdSessions.isEmpty, "No stream may be created for rejected starts")
    }

    @MainActor
    func testLatestFrameWinsSingleSlotAndRejectsWrongWindowOrIdleReplay() async throws {
        let backend = MockWindowCaptureBackend()
        let win = ShareableWindowInfo(
            id: 42,
            appName: "Terminal",
            title: "Build",
            owningPID: 700,
            bundleIdentifier: "com.apple.Terminal",
            windowLayer: 0,
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            isOnScreen: true
        )
        backend.windows = [win]

        let capture = WindowCapture(backend: backend, livenessCheckIntervalNanoseconds: 5_000_000_000)
        var receivedFirstBytes: [UInt8] = []
        let gotLatest = expectation(description: "Received latest frame")
        capture.onFrame = { data, width, height in
            XCTAssertEqual(width, 64)
            XCTAssertEqual(height, 48)
            if let first = data.first {
                receivedFirstBytes.append(first)
                if first == 0x03 {
                    gotLatest.fulfill()
                }
            }
        }

        try await capture.start(
            window: CaptureWindow(id: 42, appName: "Terminal", title: "Build", owningPID: 700, bundleIdentifier: "com.apple.Terminal"),
            fps: 1.0
        )
        let session = try XCTUnwrap(backend.createdSessions.last)

        let frameSize = NV12FramePacker.expectedByteCount(width: 64, height: 48)
        // Emit wrong window ID -> rejected.
        session.emit(.frame(data: Data(repeating: 0x99, count: frameSize), width: 64, height: 48, windowID: 99))
        // Emit oversized frame (>1280x720) -> rejected.
        session.emit(.frame(data: Data(repeating: 0x88, count: 1920 * 1080 * 3 / 2), width: 1920, height: 1080, windowID: 42))
        // Emit 3 rapid valid frames before MainActor drains -> latest frame (0x03) wins!
        session.emit(.frame(data: Data(repeating: 0x01, count: frameSize), width: 64, height: 48, windowID: 42))
        session.emit(.frame(data: Data(repeating: 0x02, count: frameSize), width: 64, height: 48, windowID: 42))
        session.emit(.frame(data: Data(repeating: 0x03, count: frameSize), width: 64, height: 48, windowID: 42))

        await fulfillment(of: [gotLatest], timeout: 2.0)

        // Idle event must NOT replay the previous frame.
        session.emit(.idle)
        try await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertEqual(receivedFirstBytes, [0x03])
        XCTAssertEqual(capture.droppedFrameCount, 2)
        capture.stop()
    }

    @MainActor
    func testMinimizedAndClosedWindowsStopCaptureAndNotifyFailure() async throws {
        let backend = MockWindowCaptureBackend()
        let win = ShareableWindowInfo(
            id: 55,
            appName: "Browser",
            title: "Docs",
            owningPID: 700,
            bundleIdentifier: "com.example.browser",
            windowLayer: 0,
            frame: CGRect(x: 0, y: 0, width: 1000, height: 700),
            isOnScreen: true
        )
        backend.windows = [win]
        backend.setLiveness(.visible, for: 55)

        // Case 1: Minimized detected immediately on .suspended event.
        let capture1 = WindowCapture(backend: backend, livenessCheckIntervalNanoseconds: 5_000_000_000)
        let minimizedExp = expectation(description: "Minimized failure reported")
        var minimizedMsg: String?
        capture1.onFailure = { msg in
            minimizedMsg = msg
            minimizedExp.fulfill()
        }

        try await capture1.start(
            window: CaptureWindow(id: 55, appName: "Browser", title: "Docs", owningPID: 700, bundleIdentifier: "com.example.browser"),
            fps: 1
        )
        let session1 = try XCTUnwrap(backend.createdSessions.last)
        backend.setLiveness(.minimized, for: 55)
        session1.emit(.suspended)

        await fulfillment(of: [minimizedExp], timeout: 2.0)
        XCTAssertFalse(capture1.isCapturing)
        XCTAssertTrue(minimizedMsg?.localizedCaseInsensitiveContains("minimized") == true)

        // Case 2: Window closed silently detected by liveness monitor.
        backend.setLiveness(.visible, for: 55)
        let capture2 = WindowCapture(backend: backend, livenessCheckIntervalNanoseconds: 25_000_000)
        let closedExp = expectation(description: "Closed failure reported")
        var closedMsg: String?
        capture2.onFailure = { msg in
            closedMsg = msg
            closedExp.fulfill()
        }

        try await capture2.start(
            window: CaptureWindow(id: 55, appName: "Browser", title: "Docs", owningPID: 700, bundleIdentifier: "com.example.browser"),
            fps: 1
        )
        backend.setLiveness(.closed, for: 55)

        await fulfillment(of: [closedExp], timeout: 2.0)
        XCTAssertFalse(capture2.isCapturing)
        XCTAssertTrue(closedMsg?.localizedCaseInsensitiveContains("closed") == true)
    }

    @MainActor
    func testStopDuringAsyncStartCancelsAndStopsOrphanedStream() async throws {
        let backend = MockWindowCaptureBackend()
        let win = ShareableWindowInfo(
            id: 77,
            appName: "Editor",
            title: "Main.swift",
            owningPID: 700,
            bundleIdentifier: "com.example.editor",
            windowLayer: 0,
            frame: CGRect(x: 0, y: 0, width: 1000, height: 700),
            isOnScreen: true
        )
        backend.windows = [win]

        let boundWin = CaptureWindow(id: 77, appName: "Editor", title: "Main.swift", owningPID: 700, bundleIdentifier: "com.example.editor")

        // Race 1: stop() called while awaiting listShareableWindows().
        backend.suspendNextList = true
        let capture1 = WindowCapture(backend: backend)
        let startTask1 = Task { @MainActor in
            try await capture1.start(window: boundWin, fps: 1)
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        capture1.stop()
        backend.resumeSuspendedList()

        do {
            try await startTask1.value
            XCTFail("Expected cancellation error")
        } catch let error as WindowCaptureError {
            XCTAssertEqual(error, .cancelled)
        }
        XCTAssertTrue(backend.createdSessions.isEmpty)

        // Race 2: stop() called while awaiting session.startCapture().
        backend.suspendNextStart = true
        let capture2 = WindowCapture(backend: backend)
        var leakedFrames = 0
        capture2.onFrame = { _, _, _ in leakedFrames += 1 }

        let startTask2 = Task { @MainActor in
            try await capture2.start(window: boundWin, fps: 1)
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        let orphanedSession = try XCTUnwrap(backend.createdSessions.last)

        capture2.stop()
        orphanedSession.resumeSuspendedStart(with: .success(()))

        do {
            try await startTask2.value
            XCTFail("Expected cancellation error")
        } catch let error as WindowCaptureError {
            XCTAssertEqual(error, .cancelled)
        }

        // Orphaned session must be stopped and any late frame from it must be dropped.
        try await Task.sleep(nanoseconds: 30_000_000)
        let frameBytes = Data(repeating: 0x44, count: NV12FramePacker.expectedByteCount(width: 32, height: 32))
        orphanedSession.emit(.frame(data: frameBytes, width: 32, height: 32, windowID: 77))
        try await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertEqual(orphanedSession.stopCallCount, 1)
        XCTAssertEqual(leakedFrames, 0)
        XCTAssertFalse(capture2.isCapturing)
    }

    @MainActor
    func testQuickRestartGenerationIsolationAndIntentionalStopSuppressesFailure() async throws {
        let backend = MockWindowCaptureBackend()
        backend.emitStoppedEventOnStop = true
        backend.windows = [
            ShareableWindowInfo(id: 100, appName: "AppA", title: "A", owningPID: 700, bundleIdentifier: "com.a", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 800, height: 600), isOnScreen: true),
            ShareableWindowInfo(id: 200, appName: "AppB", title: "B", owningPID: 701, bundleIdentifier: "com.b", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 800, height: 600), isOnScreen: true),
        ]

        let capture = WindowCapture(backend: backend, livenessCheckIntervalNanoseconds: 5_000_000_000)
        var deliveredMarkers: [UInt8] = []
        var failureMessages: [String] = []
        let gotWindowB = expectation(description: "Received frame from window B")

        capture.onFailure = { failureMessages.append($0) }
        capture.onFrame = { data, _, _ in
            if let b = data.first {
                deliveredMarkers.append(b)
                if b == 0xBB {
                    gotWindowB.fulfill()
                }
            }
        }

        try await capture.start(window: CaptureWindow(id: 100, appName: "AppA", title: "A", owningPID: 700, bundleIdentifier: "com.a"), fps: 1)
        let sessionA = try XCTUnwrap(backend.createdSessions.last)

        let frameSize = NV12FramePacker.expectedByteCount(width: 32, height: 32)
        // Queue a frame from A, then immediately stop and start B before A's frame drains!
        sessionA.emit(.frame(data: Data(repeating: 0xAA, count: frameSize), width: 32, height: 32, windowID: 100))
        capture.stop()
        try await capture.start(window: CaptureWindow(id: 200, appName: "AppB", title: "B", owningPID: 701, bundleIdentifier: "com.b"), fps: 1)
        let sessionB = try XCTUnwrap(backend.createdSessions.last)

        // Emit late frame and late error from old session A after session B is active.
        sessionA.emit(.frame(data: Data(repeating: 0xAA, count: frameSize), width: 32, height: 32, windowID: 100))
        sessionA.emit(.error(message: "Old session A error", isPermissionError: false))

        // Emit valid frame from session B.
        sessionB.emit(.frame(data: Data(repeating: 0xBB, count: frameSize), width: 32, height: 32, windowID: 200))

        await fulfillment(of: [gotWindowB], timeout: 2.0)
        capture.stop()
        try await Task.sleep(nanoseconds: 40_000_000)

        XCTAssertEqual(deliveredMarkers, [0xBB], "Zero frames from stopped session A may leak into session B")
        XCTAssertTrue(failureMessages.isEmpty, "Intentional stop and stale session errors must not trigger onFailure")
    }

    @MainActor
    func testOverlappingStartSupersedesEarlierPendingStartWithoutClobberingNewSession() async throws {
        let backend = MockWindowCaptureBackend()
        backend.windows = [
            ShareableWindowInfo(id: 10, appName: "First", title: "A", owningPID: 700, bundleIdentifier: "com.first", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 800, height: 600), isOnScreen: true),
            ShareableWindowInfo(id: 20, appName: "Second", title: "B", owningPID: 701, bundleIdentifier: "com.second", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 800, height: 600), isOnScreen: true),
        ]

        let capture = WindowCapture(backend: backend, livenessCheckIntervalNanoseconds: 5_000_000_000)
        var deliveredMarkers: [UInt8] = []
        let gotSecond = expectation(description: "Received frame from second session")
        capture.onFrame = { data, _, _ in
            if let b = data.first {
                deliveredMarkers.append(b)
                if b == 0x22 {
                    gotSecond.fulfill()
                }
            }
        }

        backend.suspendNextStart = true
        let startFirst = Task { @MainActor in
            try await capture.start(
                window: CaptureWindow(id: 10, appName: "First", title: "A", owningPID: 700, bundleIdentifier: "com.first"),
                fps: 1
            )
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        let firstSession = try XCTUnwrap(backend.createdSessions.first)

        // Start second window while first startCapture() is still suspended.
        try await capture.start(
            window: CaptureWindow(id: 20, appName: "Second", title: "B", owningPID: 701, bundleIdentifier: "com.second"),
            fps: 1
        )
        let secondSession = try XCTUnwrap(backend.createdSessions.last)

        // Resume the superseded first session with an error; it must throw .cancelled and NOT disturb session 2.
        firstSession.resumeSuspendedStart(with: .failure(WindowCaptureError.streamStartFailed("late error")))
        do {
            try await startFirst.value
            XCTFail("Expected .cancelled for superseded start")
        } catch let error as WindowCaptureError {
            XCTAssertEqual(error, .cancelled)
        }

        XCTAssertTrue(capture.isCapturing)
        let frameSize = NV12FramePacker.expectedByteCount(width: 32, height: 32)
        firstSession.emit(.frame(data: Data(repeating: 0x11, count: frameSize), width: 32, height: 32, windowID: 10))
        secondSession.emit(.frame(data: Data(repeating: 0x22, count: frameSize), width: 32, height: 32, windowID: 20))

        await fulfillment(of: [gotSecond], timeout: 2.0)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(firstSession.stopCallCount, 1)
        XCTAssertEqual(deliveredMarkers, [0x22])
        capture.stop()
    }

    @MainActor
    func testPermissionRevokedMidStreamStopsCaptureAndReportsFailure() async throws {
        let backend = MockWindowCaptureBackend()
        backend.windows = [
            ShareableWindowInfo(id: 88, appName: "Code", title: "Repo", owningPID: 700, bundleIdentifier: "com.code", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 1000, height: 700), isOnScreen: true),
        ]

        let capture = WindowCapture(backend: backend, livenessCheckIntervalNanoseconds: 25_000_000)
        let revokedExp = expectation(description: "Permission revocation reported")
        var message: String?
        capture.onFailure = { msg in
            message = msg
            revokedExp.fulfill()
        }

        try await capture.start(
            window: CaptureWindow(id: 88, appName: "Code", title: "Repo", owningPID: 700, bundleIdentifier: "com.code"),
            fps: 1
        )
        backend.permissionGranted = false

        await fulfillment(of: [revokedExp], timeout: 2.0)
        XCTAssertFalse(capture.isCapturing)
        XCTAssertTrue(message?.localizedCaseInsensitiveContains("permission") == true)
    }

    @MainActor
    func testWindowLivenessTreatsAbsentOnscreenKeyAsOffscreenAndDetectsOwnerPIDReuse() async throws {
        let validBounds = CGRect(x: 0, y: 0, width: 800, height: 600).dictionaryRepresentation

        // Missing kCGWindowIsOnscreen key must be treated as offscreen (.minimized), per CGWindow.h.
        let missingOnscreenKeyInfo: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: 700),
            kCGWindowBounds as String: validBounds,
        ]
        XCTAssertEqual(
            WindowSelectionPolicy.windowLiveness(from: missingOnscreenKeyInfo, expectedOwnerPID: 700),
            .minimized,
            "Absent kCGWindowIsOnscreen key must be treated as offscreen"
        )

        // Explicit false (Bool and NSNumber) -> .minimized.
        XCTAssertEqual(
            WindowSelectionPolicy.windowLiveness(
                from: [kCGWindowIsOnscreen as String: false, kCGWindowBounds as String: validBounds],
                expectedOwnerPID: 700
            ),
            .minimized
        )
        XCTAssertEqual(
            WindowSelectionPolicy.windowLiveness(
                from: [kCGWindowIsOnscreen as String: NSNumber(value: false), kCGWindowBounds as String: validBounds],
                expectedOwnerPID: 700
            ),
            .minimized
        )

        // Explicit true with valid bounds and matching PID -> .visible.
        let visibleInfo: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: 700),
            kCGWindowIsOnscreen as String: NSNumber(value: true),
            kCGWindowBounds as String: validBounds,
        ]
        XCTAssertEqual(
            WindowSelectionPolicy.windowLiveness(from: visibleInfo, expectedOwnerPID: 700),
            .visible
        )

        // Explicit true but zero bounds -> .minimized.
        let zeroBounds = CGRect(x: 0, y: 0, width: 0, height: 0).dictionaryRepresentation
        XCTAssertEqual(
            WindowSelectionPolicy.windowLiveness(
                from: [kCGWindowIsOnscreen as String: true, kCGWindowBounds as String: zeroBounds],
                expectedOwnerPID: 700
            ),
            .minimized
        )

        // nil window info -> .closed.
        XCTAssertEqual(WindowSelectionPolicy.windowLiveness(from: nil, expectedOwnerPID: 700), .closed)

        // Window ID reused mid-stream by a different PID -> .closed.
        let reusedPIDInfo: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: 888),
            kCGWindowIsOnscreen as String: NSNumber(value: true),
            kCGWindowBounds as String: validBounds,
        ]
        XCTAssertEqual(
            WindowSelectionPolicy.windowLiveness(from: reusedPIDInfo, expectedOwnerPID: 700),
            .closed,
            "Mid-stream window ID reuse by another PID must be treated as closed"
        )

        // End-to-end WindowCapture proof: missing kCGWindowIsOnscreen stops capture via handleLiveness.
        let backend = MockWindowCaptureBackend()
        backend.windows = [
            ShareableWindowInfo(id: 301, appName: "Safari", title: "Spec", owningPID: 700, bundleIdentifier: "com.apple.Safari", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 900, height: 700), isOnScreen: true),
        ]
        backend.setCustomLivenessProvider { _, expectedPID in
            let infoMissingOnscreen: [String: Any] = [
                kCGWindowOwnerPID as String: NSNumber(value: 700),
                kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 900, height: 700).dictionaryRepresentation,
            ]
            return WindowSelectionPolicy.windowLiveness(from: infoMissingOnscreen, expectedOwnerPID: expectedPID)
        }

        let listed = try await WindowCapture.windows(using: backend)
        let target = try XCTUnwrap(listed.first)
        let capture = WindowCapture(backend: backend, livenessCheckIntervalNanoseconds: 20_000_000)
        let offscreenExp = expectation(description: "Missing kCGWindowIsOnscreen stops capture")
        var failureMsg: String?
        capture.onFailure = { msg in
            failureMsg = msg
            offscreenExp.fulfill()
        }

        try await capture.start(window: target, fps: 1)
        await fulfillment(of: [offscreenExp], timeout: 2.0)
        XCTAssertFalse(capture.isCapturing)
        XCTAssertTrue(failureMsg?.localizedCaseInsensitiveContains("minimized") == true)
    }

    @MainActor
    func testCaptureWindowOwnerBindingRejectsReusedWindowIDsAndAbsentOrNonEligibleOwners() async throws {
        // Public init(id:appName:title:) remains available for simulated/offline tests.
        let simulated = CaptureWindow(id: 101, appName: "Sketchbook", title: "Trail map")
        XCTAssertEqual(simulated.id, 101)
        XCTAssertEqual(simulated.appName, "Sketchbook")
        XCTAssertEqual(simulated.title, "Trail map")

        let backend = MockWindowCaptureBackend()
        backend.windows = [
            ShareableWindowInfo(id: 42, appName: "Safari", title: "Docs", owningPID: 700, bundleIdentifier: "com.apple.Safari", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 1000, height: 700), isOnScreen: true),
        ]
        let listed = try await WindowCapture.windows(using: backend)
        let originalSafari = try XCTUnwrap(listed.first)
        XCTAssertEqual(originalSafari.owningPID, 700)
        XCTAssertEqual(originalSafari.bundleIdentifier, "com.apple.Safari")

        let capture = WindowCapture(backend: backend)

        // 1. Window ID 42 reused by a different PID -> rejected!
        backend.windows = [
            ShareableWindowInfo(id: 42, appName: "1Password", title: "Vault", owningPID: 888, bundleIdentifier: "com.apple.Safari", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 1000, height: 700), isOnScreen: true),
        ]
        do {
            try await capture.start(window: originalSafari, fps: 1)
            XCTFail("Expected reused window ID (different PID) to be rejected")
        } catch let error as WindowCaptureError {
            if case .windowNotShareable = error {
                // expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // 2. Window ID 42 reused with different bundle identifier -> rejected!
        backend.windows = [
            ShareableWindowInfo(id: 42, appName: "1Password", title: "Vault", owningPID: 700, bundleIdentifier: "com.1password.1password", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 1000, height: 700), isOnScreen: true),
        ]
        do {
            try await capture.start(window: originalSafari, fps: 1)
            XCTFail("Expected reused window ID (different bundle) to be rejected")
        } catch let error as WindowCaptureError {
            if case .windowNotShareable = error {
                // expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // 3. Unbound CaptureWindow constructed via public init(id:appName:title:) -> rejected at start!
        backend.windows = [
            ShareableWindowInfo(id: 42, appName: "Safari", title: "Docs", owningPID: 700, bundleIdentifier: "com.apple.Safari", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 1000, height: 700), isOnScreen: true),
        ]
        do {
            try await capture.start(window: CaptureWindow(id: 42, appName: "Safari", title: "Docs"), fps: 1)
            XCTFail("Expected unbound CaptureWindow without owner identity to be rejected")
        } catch let error as WindowCaptureError {
            if case .windowNotShareable = error {
                // expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // 4. Target with absent owner (owningPID == 0) -> excluded by windows() and rejected by start().
        backend.windows = [
            ShareableWindowInfo(id: 43, appName: "Ghost", title: "Window", owningPID: 0, bundleIdentifier: nil, windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 800, height: 600), isOnScreen: true),
        ]
        let ownerlessWindows = try await WindowCapture.windows(using: backend)
        XCTAssertTrue(ownerlessWindows.isEmpty)
        do {
            try await capture.start(window: CaptureWindow(id: 43, appName: "Ghost", title: "Window", owningPID: 0, bundleIdentifier: nil), fps: 1)
            XCTFail("Expected absent owner PID to be rejected")
        } catch let error as WindowCaptureError {
            if case .windowNotShareable = error {
                // expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // 5. Target on non-zero overlay windowLayer -> excluded by windows() and rejected by start().
        backend.windows = [
            ShareableWindowInfo(id: 44, appName: "Overlay", title: "HUD", owningPID: 705, bundleIdentifier: "com.example.overlay", windowLayer: 25, frame: CGRect(x: 0, y: 0, width: 800, height: 600), isOnScreen: true),
        ]
        let overlayWindows = try await WindowCapture.windows(using: backend)
        XCTAssertTrue(overlayWindows.isEmpty)
        do {
            try await capture.start(window: CaptureWindow(id: 44, appName: "Overlay", title: "HUD", owningPID: 705, bundleIdentifier: "com.example.overlay"), fps: 1)
            XCTFail("Expected non-zero windowLayer to be rejected")
        } catch let error as WindowCaptureError {
            if case .windowNotShareable = error {
                // expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        XCTAssertTrue(backend.createdSessions.isEmpty, "Zero streams may be created for rejected windows")
    }

    @MainActor
    func testPermissionRecheckedBeforeDeliveringFrameBlocksPostRevocationFrames() async throws {
        let backend = MockWindowCaptureBackend()
        backend.windows = [
            ShareableWindowInfo(id: 91, appName: "Notes", title: "Private", owningPID: 700, bundleIdentifier: "com.apple.Notes", windowLayer: 0, frame: CGRect(x: 0, y: 0, width: 900, height: 600), isOnScreen: true),
        ]
        let listedForPermission = try await WindowCapture.windows(using: backend)
        let target = try XCTUnwrap(listedForPermission.first)

        // Very long liveness interval so failure MUST come from pre-delivery permission re-check!
        let capture = WindowCapture(backend: backend, livenessCheckIntervalNanoseconds: 60_000_000_000)
        var deliveredFrames = 0
        let revokedExp = expectation(description: "Pre-delivery permission check stops capture")
        var failureMsg: String?
        capture.onFrame = { _, _, _ in deliveredFrames += 1 }
        capture.onFailure = { msg in
            failureMsg = msg
            revokedExp.fulfill()
        }

        try await capture.start(window: target, fps: 1)
        let session = try XCTUnwrap(backend.createdSessions.last)

        // Revoke permission right before a valid frame arrives.
        backend.permissionGranted = false
        let frameBytes = Data(repeating: 0x55, count: NV12FramePacker.expectedByteCount(width: 32, height: 32))
        session.emit(.frame(data: frameBytes, width: 32, height: 32, windowID: 91))

        await fulfillment(of: [revokedExp], timeout: 2.0)
        XCTAssertEqual(deliveredFrames, 0, "Zero frames may be delivered once Screen Recording permission is revoked")
        XCTAssertFalse(capture.isCapturing)
        XCTAssertTrue(failureMsg?.localizedCaseInsensitiveContains("permission") == true)
    }

    func testStreamConfigurationEnablesScalesToFitAndPreservesAspectRatio() {
        let config = LiveWindowCaptureBackend.makeStreamConfiguration(width: 640, height: 480, fps: 2.0)
        XCTAssertEqual(config.width, 640)
        XCTAssertEqual(config.height, 480)
        XCTAssertEqual(config.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertTrue(config.scalesToFit, "scalesToFit must be true so resized windows are not cropped")
        XCTAssertTrue(config.preservesAspectRatio, "preservesAspectRatio must be true to avoid distortion")
        XCTAssertFalse(config.capturesAudio)
        XCTAssertTrue(config.excludesCurrentProcessAudio)
        XCTAssertFalse(config.showsCursor)
        XCTAssertTrue(config.ignoreShadowsSingleWindow)
        if #available(macOS 14.2, *) {
            XCTAssertFalse(config.includeChildWindows)
        }
        XCTAssertEqual(CMTimeGetSeconds(config.minimumFrameInterval), 0.5, accuracy: 0.001)
    }
}

private func makePaddedNV12PixelBuffer(
    width: Int,
    height: Int,
    pixelFormat: OSType,
    alignment: Int
) throws -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    let attrs: [CFString: Any] = [
        kCVPixelBufferBytesPerRowAlignmentKey: alignment,
    ]
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        pixelFormat,
        attrs as CFDictionary,
        &pixelBuffer
    )
    XCTAssertEqual(status, kCVReturnSuccess)
    return try XCTUnwrap(pixelBuffer)
}

private func makeSampleBuffer(
    pixelBuffer: CVPixelBuffer,
    status: SCFrameStatus
) throws -> CMSampleBuffer {
    var formatDescription: CMVideoFormatDescription?
    let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: kCFAllocatorDefault,
        imageBuffer: pixelBuffer,
        formatDescriptionOut: &formatDescription
    )
    XCTAssertEqual(fmtStatus, noErr)

    var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: 30),
        presentationTimeStamp: CMTime(value: 1, timescale: 30),
        decodeTimeStamp: .invalid
    )
    var sampleBuffer: CMSampleBuffer?
    let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
        allocator: kCFAllocatorDefault,
        imageBuffer: pixelBuffer,
        formatDescription: try XCTUnwrap(formatDescription),
        sampleTiming: &timing,
        sampleBufferOut: &sampleBuffer
    )
    XCTAssertEqual(sbStatus, noErr)
    let created = try XCTUnwrap(sampleBuffer)

    if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(created, createIfNecessary: true) {
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachmentsArray, 0), to: CFMutableDictionary.self)
        let key = Unmanaged.passUnretained(SCStreamFrameInfo.status.rawValue as CFString).toOpaque()
        let val = Unmanaged.passRetained(NSNumber(value: status.rawValue)).toOpaque()
        CFDictionarySetValue(dict, key, val)
    }
    return created
}
