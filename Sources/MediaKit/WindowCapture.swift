import CoreGraphics
import CoreMedia
import Foundation
import os
@preconcurrency import ScreenCaptureKit

public struct CaptureWindow: Identifiable, Hashable, Sendable {
    public let id: UInt32
    public let appName: String
    public let title: String
    let owningPID: pid_t?
    let bundleIdentifier: String?

    public init(id: UInt32, appName: String, title: String) {
        self.id = id
        self.appName = appName
        self.title = title
        self.owningPID = nil
        self.bundleIdentifier = nil
    }

    init(
        id: UInt32,
        appName: String,
        title: String,
        owningPID: pid_t,
        bundleIdentifier: String?
    ) {
        self.id = id
        self.appName = appName
        self.title = title
        self.owningPID = owningPID
        self.bundleIdentifier = WindowSelectionPolicy.normalizedBundleID(bundleIdentifier)
    }
}

enum WindowLiveness: Equatable, Sendable {
    case visible
    case minimized
    case closed
}

enum CaptureStreamEvent: Sendable {
    case frame(data: Data, width: Int, height: Int, windowID: UInt32)
    case idle
    case blank
    case suspended
    case stopped
    case error(message: String, isPermissionError: Bool)
}

struct ShareableWindowInfo: @unchecked Sendable {
    let id: UInt32
    let appName: String
    let title: String
    let owningPID: pid_t
    let bundleIdentifier: String?
    let windowLayer: Int
    let frame: CGRect
    let isOnScreen: Bool
    let scWindow: SCWindow?

    init(
        id: UInt32,
        appName: String,
        title: String,
        owningPID: pid_t,
        bundleIdentifier: String?,
        windowLayer: Int,
        frame: CGRect,
        isOnScreen: Bool,
        scWindow: SCWindow? = nil
    ) {
        self.id = id
        self.appName = appName
        self.title = title
        self.owningPID = owningPID
        self.bundleIdentifier = bundleIdentifier
        self.windowLayer = windowLayer
        self.frame = frame
        self.isOnScreen = isOnScreen
        self.scWindow = scWindow
    }
}

protocol CaptureStreamSession: AnyObject, Sendable {
    func startCapture() async throws
    func stopCapture() async throws
}

protocol WindowCaptureBackend: Sendable {
    func hasPermission() -> Bool
    func currentProcessID() -> pid_t
    func currentBundleIdentifier() -> String?
    func listShareableWindows() async throws -> [ShareableWindowInfo]
    func checkWindowLiveness(windowID: UInt32, expectedOwnerPID: pid_t?) -> WindowLiveness
    func createStream(
        for window: ShareableWindowInfo,
        fps: Double,
        onEvent: @escaping @Sendable (CaptureStreamEvent) -> Void
    ) throws -> any CaptureStreamSession
}

enum WindowSelectionPolicy {
    static func normalizedBundleID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    static func hasEligibleOwner(_ window: ShareableWindowInfo) -> Bool {
        guard window.owningPID > 0 else { return false }
        let hasAppName = !window.appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasBundle = normalizedBundleID(window.bundleIdentifier) != nil
        return hasAppName || hasBundle
    }

    static func isOwnApplication(
        window: ShareableWindowInfo,
        currentPID: pid_t,
        currentBundleID: String?
    ) -> Bool {
        if window.owningPID == currentPID {
            return true
        }
        if let currentBundle = normalizedBundleID(currentBundleID),
           let windowBundle = normalizedBundleID(window.bundleIdentifier),
           windowBundle == currentBundle
        {
            return true
        }
        return false
    }

    static func filterShareableWindows(
        _ windows: [ShareableWindowInfo],
        currentPID: pid_t,
        currentBundleID: String?
    ) -> [CaptureWindow] {
        windows
            .filter { window in
                guard !isOwnApplication(
                    window: window,
                    currentPID: currentPID,
                    currentBundleID: currentBundleID
                ) else {
                    return false
                }
                guard hasEligibleOwner(window),
                      window.windowLayer == 0,
                      window.isOnScreen,
                      window.frame.width >= 1,
                      window.frame.height >= 1
                else {
                    return false
                }
                return !window.appName.isEmpty || !window.title.isEmpty
            }
            .map {
                CaptureWindow(
                    id: $0.id,
                    appName: $0.appName,
                    title: $0.title,
                    owningPID: $0.owningPID,
                    bundleIdentifier: $0.bundleIdentifier
                )
            }
            .sorted { lhs, rhs in
                let appCmp = lhs.appName.localizedCaseInsensitiveCompare(rhs.appName)
                if appCmp != .orderedSame { return appCmp == .orderedAscending }
                let titleCmp = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                if titleCmp != .orderedSame { return titleCmp == .orderedAscending }
                return lhs.id < rhs.id
            }
    }

    /// Evaluates CGWindowListCopyWindowInfo dictionary liveness.
    /// Per CGWindow.h, an absent `kCGWindowIsOnscreen` key means the window is NOT ordered on screen.
    static func windowLiveness(
        from windowInfo: [String: Any]?,
        expectedOwnerPID: pid_t? = nil
    ) -> WindowLiveness {
        guard let info = windowInfo else {
            return .closed
        }

        if let expectedOwnerPID, expectedOwnerPID > 0 {
            let actualOwnerPID: pid_t?
            if let pidVal = info[kCGWindowOwnerPID as String] as? pid_t {
                actualOwnerPID = pidVal
            } else if let intVal = info[kCGWindowOwnerPID as String] as? Int {
                actualOwnerPID = pid_t(intVal)
            } else if let numVal = info[kCGWindowOwnerPID as String] as? NSNumber {
                actualOwnerPID = pid_t(numVal.int32Value)
            } else {
                actualOwnerPID = nil
            }
            if let actualOwnerPID, actualOwnerPID != expectedOwnerPID {
                return .closed
            }
        }

        let isOnScreen: Bool
        if let flag = info[kCGWindowIsOnscreen as String] as? Bool {
            isOnScreen = flag
        } else if let number = info[kCGWindowIsOnscreen as String] as? NSNumber {
            isOnScreen = number.boolValue
        } else {
            // Absent kCGWindowIsOnscreen means the window is offscreen (minimized/hidden/other Space).
            isOnScreen = false
        }
        guard isOnScreen else {
            return .minimized
        }

        if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
           let bounds = CGRect(dictionaryRepresentation: boundsDict),
           (bounds.width < 1 || bounds.height < 1)
        {
            return .minimized
        }
        return .visible
    }

    static func mapStreamError(_ error: Error) -> (message: String, isPermissionError: Bool) {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain {
            switch nsError.code {
            case SCStreamError.userDeclined.rawValue,
                 SCStreamError.missingEntitlements.rawValue:
                return ("Screen Recording permission was denied or revoked.", true)
            case SCStreamError.userStopped.rawValue:
                return ("Window sharing was stopped by the user.", false)
            case -3821: // SCStreamError.systemStoppedStream (macOS 15+)
                return ("Window sharing was stopped by macOS.", false)
            case SCStreamError.noCaptureSource.rawValue,
                 SCStreamError.noWindowList.rawValue:
                return ("The shared window is no longer available.", false)
            case SCStreamError.failedApplicationConnectionInvalid.rawValue,
                 SCStreamError.failedApplicationConnectionInterrupted.rawValue:
                return ("The shared window's application closed or disconnected.", false)
            default:
                break
            }
        }
        return ("Window capture stopped: \(error.localizedDescription)", false)
    }
}

private final class LiveStreamOutputBridge: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let windowID: UInt32
    private let onEvent: @Sendable (CaptureStreamEvent) -> Void

    init(windowID: UInt32, onEvent: @escaping @Sendable (CaptureStreamEvent) -> Void) {
        self.windowID = windowID
        self.onEvent = onEvent
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        switch NV12FramePacker.extractFrame(from: sampleBuffer) {
        case let .frame(data, width, height):
            onEvent(.frame(data: data, width: width, height: height, windowID: windowID))
        case .idle, .started, .invalid:
            onEvent(.idle)
        case .blank:
            onEvent(.blank)
        case .suspended:
            onEvent(.suspended)
        case .stopped:
            onEvent(.stopped)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let mapped = WindowSelectionPolicy.mapStreamError(error)
        onEvent(.error(message: mapped.message, isPermissionError: mapped.isPermissionError))
    }
}

private final class LiveCaptureStreamSession: CaptureStreamSession, @unchecked Sendable {
    private let stream: SCStream
    private let bridge: LiveStreamOutputBridge

    init(stream: SCStream, bridge: LiveStreamOutputBridge) {
        self.stream = stream
        self.bridge = bridge
    }

    func startCapture() async throws {
        try await stream.startCapture()
    }

    func stopCapture() async throws {
        try await stream.stopCapture()
    }
}

struct LiveWindowCaptureBackend: WindowCaptureBackend {
    func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    func currentProcessID() -> pid_t {
        ProcessInfo.processInfo.processIdentifier
    }

    func currentBundleIdentifier() -> String? {
        Bundle.main.bundleIdentifier
    }

    func listShareableWindows() async throws -> [ShareableWindowInfo] {
        guard hasPermission() else {
            throw WindowCaptureError.permissionDenied
        }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        } catch {
            let mapped = WindowSelectionPolicy.mapStreamError(error)
            if mapped.isPermissionError {
                throw WindowCaptureError.permissionDenied
            }
            throw WindowCaptureError.streamStartFailed(mapped.message)
        }

        return content.windows.map { scWindow in
            ShareableWindowInfo(
                id: scWindow.windowID,
                appName: scWindow.owningApplication?.applicationName ?? "",
                title: scWindow.title ?? "",
                owningPID: scWindow.owningApplication?.processID ?? 0,
                bundleIdentifier: scWindow.owningApplication?.bundleIdentifier,
                windowLayer: scWindow.windowLayer,
                frame: scWindow.frame,
                isOnScreen: scWindow.isOnScreen,
                scWindow: scWindow
            )
        }
    }

    func checkWindowLiveness(windowID: UInt32, expectedOwnerPID: pid_t?) -> WindowLiveness {
        let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowID))
            as? [[String: Any]]
        return WindowSelectionPolicy.windowLiveness(
            from: infoList?.first,
            expectedOwnerPID: expectedOwnerPID
        )
    }

    static func makeStreamConfiguration(
        width: Int,
        height: Int,
        fps: Double
    ) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.minimumFrameInterval = CMTime(seconds: 1.0 / fps, preferredTimescale: 600)
        config.queueDepth = 3
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        // Scale up and down with preserved aspect ratio so resized windows are never cropped.
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.capturesAudio = false
        config.excludesCurrentProcessAudio = true
        if #available(macOS 14.2, *) {
            config.includeChildWindows = false
        }
        return config
    }

    func createStream(
        for window: ShareableWindowInfo,
        fps: Double,
        onEvent: @escaping @Sendable (CaptureStreamEvent) -> Void
    ) throws -> any CaptureStreamSession {
        guard let scWindow = window.scWindow else {
            throw WindowCaptureError.windowNotFound(window.id)
        }

        // Single-window only desktopIndependentWindow filter; never fall back to display capture.
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        if #available(macOS 14.2, *) {
            filter.includeMenuBar = false
        }

        let contentRect = filter.contentRect.width > 0 && filter.contentRect.height > 0
            ? filter.contentRect
            : window.frame
        let scale = filter.pointPixelScale > 0 ? CGFloat(filter.pointPixelScale) : 1.0
        guard let dimensions = CaptureGeometry.targetDimensions(
            contentWidth: contentRect.width,
            contentHeight: contentRect.height,
            scale: scale
        ) else {
            throw WindowCaptureError.windowNotShareable("Window has invalid dimensions.")
        }

        let config = Self.makeStreamConfiguration(
            width: dimensions.width,
            height: dimensions.height,
            fps: fps
        )

        let bridge = LiveStreamOutputBridge(windowID: window.id, onEvent: onEvent)
        let stream = SCStream(filter: filter, configuration: config, delegate: bridge)
        let sampleQueue = DispatchQueue(label: "sightline.mediakit.windowcapture", qos: .userInitiated)
        do {
            try stream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: sampleQueue)
        } catch {
            throw WindowCaptureError.streamStartFailed(error.localizedDescription)
        }
        return LiveCaptureStreamSession(stream: stream, bridge: bridge)
    }
}

/// Lock-protected cleanup box so `WindowCapture.deinit` can tear down active resources safely.
private final class CaptureCleanupBox: Sendable {
    private struct State {
        var session: (any CaptureStreamSession)?
        var livenessTask: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func set(session: (any CaptureStreamSession)?, livenessTask: Task<Void, Never>?) {
        state.withLock {
            $0.session = session
            $0.livenessTask = livenessTask
        }
    }

    func tearDown() {
        let taken = state.withLock { current -> (session: (any CaptureStreamSession)?, task: Task<Void, Never>?) in
            let old = (current.session, current.livenessTask)
            current.session = nil
            current.livenessTask = nil
            return old
        }
        taken.task?.cancel()
        if let session = taken.session {
            Task.detached(priority: .utility) {
                try? await session.stopCapture()
            }
        }
    }
}

@MainActor
public final class WindowCapture {
    public var onFrame: ((Data, Int, Int) -> Void)?
    public var onFailure: ((String) -> Void)?

    private let backend: any WindowCaptureBackend
    private let frameSlot: BoundedFrameSlot
    private let livenessCheckIntervalNanoseconds: UInt64
    private let cleanupBox = CaptureCleanupBox()

    private var generationCounter: UInt64 = 0
    private var pendingStartGeneration: UInt64?
    private var activeGeneration: UInt64?
    private var activeWindowID: UInt32?
    private var activeOwnerPID: pid_t?

    public convenience init() {
        self.init(
            backend: LiveWindowCaptureBackend(),
            livenessCheckIntervalNanoseconds: 1_000_000_000
        )
    }

    init(
        backend: any WindowCaptureBackend,
        frameSlot: BoundedFrameSlot = BoundedFrameSlot(),
        livenessCheckIntervalNanoseconds: UInt64 = 1_000_000_000
    ) {
        self.backend = backend
        self.frameSlot = frameSlot
        self.livenessCheckIntervalNanoseconds = livenessCheckIntervalNanoseconds
    }

    deinit {
        frameSlot.deactivate()
        cleanupBox.tearDown()
    }

    public static func windows() async throws -> [CaptureWindow] {
        try await windows(using: LiveWindowCaptureBackend())
    }

    static func windows(using backend: any WindowCaptureBackend) async throws -> [CaptureWindow] {
        guard backend.hasPermission() else {
            throw WindowCaptureError.permissionDenied
        }
        let all = try await backend.listShareableWindows()
        return WindowSelectionPolicy.filterShareableWindows(
            all,
            currentPID: backend.currentProcessID(),
            currentBundleID: backend.currentBundleIdentifier()
        )
    }

    /// Starts single-window NV12 capture (capped <= 1280x720, no system audio, never own app).
    public func start(window: CaptureWindow, fps: Double) async throws {
        guard fps.isFinite, fps > 0 else {
            throw WindowCaptureError.invalidFPS(fps)
        }
        let clampedFPS = min(fps, 60.0)

        // Immediately revoke any prior session or in-flight startup.
        stop()

        generationCounter &+= 1
        let startGeneration = generationCounter
        pendingStartGeneration = startGeneration

        guard backend.hasPermission() else {
            clearPendingStartIfMatching(startGeneration)
            throw WindowCaptureError.permissionDenied
        }

        let candidates: [ShareableWindowInfo]
        do {
            candidates = try await backend.listShareableWindows()
        } catch {
            clearPendingStartIfMatching(startGeneration)
            throw error
        }

        // Stop or another start may have occurred while awaiting shareable windows.
        guard pendingStartGeneration == startGeneration else {
            throw WindowCaptureError.cancelled
        }

        guard let target = candidates.first(where: { $0.id == window.id }) else {
            clearPendingStartIfMatching(startGeneration)
            throw WindowCaptureError.windowNotFound(window.id)
        }

        if WindowSelectionPolicy.isOwnApplication(
            window: target,
            currentPID: backend.currentProcessID(),
            currentBundleID: backend.currentBundleIdentifier()
        ) {
            clearPendingStartIfMatching(startGeneration)
            throw WindowCaptureError.selfCaptureForbidden
        }

        guard WindowSelectionPolicy.hasEligibleOwner(target) else {
            clearPendingStartIfMatching(startGeneration)
            throw WindowCaptureError.windowNotShareable("The selected window does not have an eligible owning application.")
        }

        guard target.windowLayer == 0 else {
            clearPendingStartIfMatching(startGeneration)
            throw WindowCaptureError.windowNotShareable("The selected window is not a standard shareable window.")
        }

        guard target.isOnScreen,
              target.frame.width >= 1,
              target.frame.height >= 1
        else {
            clearPendingStartIfMatching(startGeneration)
            throw WindowCaptureError.windowNotShareable("The selected window is minimized or hidden.")
        }

        guard let boundOwnerPID = window.owningPID, boundOwnerPID > 0 else {
            clearPendingStartIfMatching(startGeneration)
            throw WindowCaptureError.windowNotShareable("The selected window is missing bound owner identity.")
        }
        let expectedBundle = WindowSelectionPolicy.normalizedBundleID(window.bundleIdentifier)
        let actualBundle = WindowSelectionPolicy.normalizedBundleID(target.bundleIdentifier)
        guard target.owningPID == boundOwnerPID, actualBundle == expectedBundle else {
            clearPendingStartIfMatching(startGeneration)
            throw WindowCaptureError.windowNotShareable("The selected window is no longer owned by the original application.")
        }

        let slot = self.frameSlot
        let targetID = target.id
        let targetOwnerPID = target.owningPID

        let session: any CaptureStreamSession
        do {
            session = try backend.createStream(for: target, fps: clampedFPS) { [weak self] event in
                switch event {
                case let .frame(data, width, height, windowID):
                    guard windowID == targetID,
                          width >= 2,
                          height >= 2,
                          width <= CaptureGeometry.maxWidth,
                          height <= CaptureGeometry.maxHeight,
                          width % 2 == 0,
                          height % 2 == 0,
                          data.count == NV12FramePacker.expectedByteCount(width: width, height: height)
                    else {
                        return
                    }
                    if slot.store(
                        data: data,
                        width: width,
                        height: height,
                        generation: startGeneration,
                        windowID: targetID
                    ) {
                        Task { @MainActor [weak self] in
                            self?.drainFrameSlot(forGeneration: startGeneration, windowID: targetID)
                        }
                    }

                case .idle:
                    // Never replay cached frames when content is idle.
                    return

                case .blank, .suspended:
                    Task { @MainActor [weak self] in
                        self?.handlePotentialWindowUnavailable(forGeneration: startGeneration, windowID: targetID)
                    }

                case .stopped:
                    Task { @MainActor [weak self] in
                        self?.handleStreamFailure(
                            "The shared window stream stopped.",
                            forGeneration: startGeneration
                        )
                    }

                case let .error(message, _):
                    Task { @MainActor [weak self] in
                        self?.handleStreamFailure(message, forGeneration: startGeneration)
                    }
                }
            }
        } catch {
            clearPendingStartIfMatching(startGeneration)
            throw error
        }

        // Open the frame gate for this generation right before starting the stream so early
        // valid frames are not lost, while any stop() immediately revokes it.
        slot.activate(generation: startGeneration, windowID: targetID)
        activeGeneration = startGeneration
        activeWindowID = targetID
        activeOwnerPID = targetOwnerPID

        do {
            try await session.startCapture()
        } catch {
            let wasCancelled = pendingStartGeneration != startGeneration
            if !wasCancelled {
                slot.deactivate()
                activeGeneration = nil
                activeWindowID = nil
                activeOwnerPID = nil
                pendingStartGeneration = nil
            }
            Task.detached(priority: .utility) {
                try? await session.stopCapture()
            }
            if wasCancelled {
                throw WindowCaptureError.cancelled
            }
            let mapped = WindowSelectionPolicy.mapStreamError(error)
            if mapped.isPermissionError {
                throw WindowCaptureError.permissionDenied
            }
            throw WindowCaptureError.streamStartFailed(mapped.message)
        }

        // Re-check after awaiting startCapture(): if stop() or a newer start() intervened,
        // immediately shut down the orphaned stream and refuse to activate it.
        guard pendingStartGeneration == startGeneration,
              activeGeneration == startGeneration
        else {
            Task.detached(priority: .utility) {
                try? await session.stopCapture()
            }
            throw WindowCaptureError.cancelled
        }

        pendingStartGeneration = nil
        let livenessTask = startLivenessMonitor(
            forGeneration: startGeneration,
            windowID: targetID,
            ownerPID: targetOwnerPID
        )
        cleanupBox.set(session: session, livenessTask: livenessTask)
    }

    /// Immediately revokes frame delivery, purges any buffered frame, and tears down the stream.
    public func stop() {
        generationCounter &+= 1
        pendingStartGeneration = nil
        activeGeneration = nil
        activeWindowID = nil
        activeOwnerPID = nil
        frameSlot.deactivate()
        cleanupBox.tearDown()
    }

    // MARK: - Internal helpers (exposed internally for deterministic tests)

    var droppedFrameCount: Int {
        frameSlot.droppedFrameCount
    }

    var isCapturing: Bool {
        activeGeneration != nil && pendingStartGeneration == nil
    }

    private func clearPendingStartIfMatching(_ generation: UInt64) {
        if pendingStartGeneration == generation {
            pendingStartGeneration = nil
        }
    }

    private func drainFrameSlot(forGeneration generation: UInt64, windowID: UInt32) {
        guard activeGeneration == generation, activeWindowID == windowID else {
            return
        }
        guard let frame = frameSlot.take(forGeneration: generation, windowID: windowID) else {
            return
        }
        guard activeGeneration == generation, activeWindowID == windowID else {
            return
        }
        // Re-check Screen Recording permission right before delivering any frame.
        guard backend.hasPermission() else {
            handleStreamFailure("Screen Recording permission was revoked.", forGeneration: generation)
            return
        }
        onFrame?(frame.data, frame.width, frame.height)
    }

    private func handlePotentialWindowUnavailable(forGeneration generation: UInt64, windowID: UInt32) {
        guard activeGeneration == generation, activeWindowID == windowID else {
            return
        }
        handleLiveness(
            backend.checkWindowLiveness(windowID: windowID, expectedOwnerPID: activeOwnerPID),
            forGeneration: generation
        )
    }

    func handleLiveness(_ liveness: WindowLiveness, forGeneration generation: UInt64) {
        guard activeGeneration == generation else {
            return
        }
        switch liveness {
        case .visible:
            return
        case .minimized:
            handleStreamFailure("The shared window was minimized or hidden.", forGeneration: generation)
        case .closed:
            handleStreamFailure("The shared window was closed.", forGeneration: generation)
        }
    }

    private func handleStreamFailure(_ message: String, forGeneration generation: UInt64) {
        guard activeGeneration == generation else {
            return
        }
        stop()
        onFailure?(message)
    }

    private func startLivenessMonitor(
        forGeneration generation: UInt64,
        windowID: UInt32,
        ownerPID: pid_t
    ) -> Task<Void, Never> {
        let interval = livenessCheckIntervalNanoseconds
        return Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: interval)
                } catch {
                    return
                }
                guard let self,
                      self.activeGeneration == generation,
                      self.activeWindowID == windowID
                else {
                    return
                }
                if !self.backend.hasPermission() {
                    self.handleStreamFailure(
                        "Screen Recording permission was revoked.",
                        forGeneration: generation
                    )
                    return
                }
                let liveness = self.backend.checkWindowLiveness(
                    windowID: windowID,
                    expectedOwnerPID: ownerPID
                )
                self.handleLiveness(liveness, forGeneration: generation)
                if liveness != .visible {
                    return
                }
            }
        }
    }
}
