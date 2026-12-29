import Darwin
import Foundation

struct LiveBridgeConfiguration: Sendable {
    var offerTimeout: TimeInterval
    var heartbeatInterval: TimeInterval
    var heartbeatTimeout: TimeInterval
    var writeStallTimeout: TimeInterval
    var maxControlQueueCount: Int
    var maxAudioBacklogBytes: Int

    static let `default` = LiveBridgeConfiguration(
        offerTimeout: 15.0,
        heartbeatInterval: 1.0,
        heartbeatTimeout: 4.0,
        writeStallTimeout: 3.0,
        maxControlQueueCount: 256,
        maxAudioBacklogBytes: WireProtocol.maxAudioBacklogBytes
    )
}

/// Owns child process lifecycle, non-blocking private pipe I/O, prioritized queuing,
/// heartbeats, and immediate kill+reap completely off the main actor.
final class LiveBridgeIO: @unchecked Sendable {
    struct Callbacks: Sendable {
        let onOfferSDP: @Sendable (String) -> Void
        let onEvent: @Sendable (Data) -> Void
        let onAudio: @Sendable (Data) -> Void
        let onFailure: @Sendable (String) -> Void
    }

    private let pythonURL: URL
    private let scriptURL: URL
    private let config: LiveBridgeConfiguration
    private let callbacks: Callbacks

    private let ioQueue = DispatchQueue(
        label: "com.sightline.livetransport.io",
        qos: .userInitiated
    )

    // Lock-protected atomic kill/close state so close() and deinit never block MainActor.
    private let stateLock = NSLock()
    private var closed = false
    private var childProcess: Process?
    private var childPID: pid_t = 0

    // Accessed strictly on `ioQueue`.
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var stdinWriteSource: DispatchSourceWrite?
    private var stdinWriteSuspended = true
    private var stdoutReadSource: DispatchSourceRead?
    private var stderrReadSource: DispatchSourceRead?
    private var heartbeatTimer: DispatchSourceTimer?

    private var decoder = WireFrameDecoder()
    private var stderrTail = Data()
    private let maxStderrTailBytes = 4096

    // Prioritized outbound buffers (ioQueue only).
    private var controlQueue: [Data] = []
    private var audioBacklog = Data()
    private var pendingVideoFrame: Data?
    private var currentWriteBuffer = Data()
    private var currentWriteOffset = 0
    private var lastWriteProgress: TimeInterval = 0
    private var writePendingSince: TimeInterval?

    // Heartbeat tracking (ioQueue only).
    private var heartbeatActive = false
    private var pingSequence: UInt32 = 0
    private var lastPong: TimeInterval = 0

    private var failureReported = false

    init(
        python: URL,
        script: URL,
        configuration: LiveBridgeConfiguration,
        callbacks: Callbacks
    ) {
        self.pythonURL = python
        self.scriptURL = script
        self.config = configuration
        self.callbacks = callbacks
    }

    deinit {
        // No handler can own this object at this point. Do not let self escape deinit.
        if closeChild() { teardownSourcesOnIOQueue() }
    }

    /// Launch child process off-main and send initial OFFER request (plus optional initial gate).
    func startAndRequestOffer(
        initialGate: (mic: Bool, video: Bool, playback: Bool, generation: UInt32)?
    ) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            guard !self.isClosed else { return }
            self.launchOnIOQueue(initialGate: initialGate)
        }
    }

    func enqueueControl(_ frame: Data, startHeartbeat: Bool = false) {
        ioQueue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            if self.controlQueue.count >= self.config.maxControlQueueCount {
                self.reportFailureOnIOQueue("Transport control queue is full")
                return
            }
            self.controlQueue.append(frame)
            if startHeartbeat {
                self.startHeartbeatOnIOQueue()
            }
            self.scheduleWriteOnIOQueue()
        }
    }

    func enqueueMediaGate(
        mic: Bool,
        video: Bool,
        playback: Bool,
        generation: UInt32
    ) {
        let frame = WireProtocol.encodeMediaGate(
            mic: mic,
            video: video,
            playback: playback,
            generation: generation
        )
        ioQueue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            if !mic {
                self.audioBacklog.removeAll(keepingCapacity: false)
            }
            if !video {
                self.pendingVideoFrame = nil
            }
            if self.controlQueue.count >= self.config.maxControlQueueCount {
                self.reportFailureOnIOQueue("Transport control queue is full")
                return
            }
            self.controlQueue.append(frame)
            self.scheduleWriteOnIOQueue()
        }
    }

    func enqueueAudio(_ pcm: Data) {
        let usable = pcm.count & ~1
        guard usable > 0 else { return }
        let trimmed = usable == pcm.count ? pcm : pcm.prefix(usable)
        ioQueue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            let cap = self.config.maxAudioBacklogBytes
            if trimmed.count >= cap {
                self.audioBacklog = Data(trimmed.suffix(cap))
            } else {
                self.audioBacklog.append(trimmed)
                let overflow = self.audioBacklog.count - cap
                if overflow > 0 {
                    let aligned = (overflow + 1) & ~1
                    self.audioBacklog.removeFirst(min(aligned, self.audioBacklog.count))
                }
            }
            self.scheduleWriteOnIOQueue()
        }
    }

    func enqueueVideoFrame(_ encodedFrame: Data) {
        ioQueue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            // Single-slot latest-frame coalescing: overwrite any unsent video frame.
            self.pendingVideoFrame = encodedFrame
            self.scheduleWriteOnIOQueue()
        }
    }

    /// Immediately SIGKILL child process and asynchronously reap it without blocking caller.
    func forceClose() {
        if closeChild() {
            ioQueue.async { [self] in teardownSourcesOnIOQueue() }
        }
    }

    private func closeChild() -> Bool {
        stateLock.lock()
        guard !closed else {
            stateLock.unlock()
            return false
        }
        closed = true
        let proc = childProcess
        let pid = childPID
        childProcess = nil
        childPID = 0
        stateLock.unlock()
        if let proc {
            if pid > 0, proc.isRunning { _ = Darwin.kill(pid, SIGKILL) }
            DispatchQueue.global(qos: .userInitiated).async { proc.waitUntilExit() }
        }
        return true
    }

    /// Synchronous helper for tests to inspect child PID.
    var activePID: pid_t {
        stateLock.lock()
        defer { stateLock.unlock() }
        return childPID
    }

    private var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closed
    }

    // MARK: - IO Queue Implementation

    private func launchOnIOQueue(
        initialGate: (mic: Bool, video: Bool, playback: Bool, generation: UInt32)?
    ) {
        let stdinP = Pipe()
        let stdoutP = Pipe()
        let stderrP = Pipe()

        let proc = Process()
        proc.executableURL = pythonURL
        proc.arguments = ["-s", "-E", "-B", "-u", scriptURL.path]
        // Strict allowlist environment: never inherit API keys or user credentials.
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

        proc.terminationHandler = { [weak self] terminated in
            guard let self else { return }
            self.ioQueue.async {
                self.handleProcessExitOnIOQueue(terminated)
            }
        }

        do {
            try proc.run()
        } catch {
            try? stdinP.fileHandleForWriting.close()
            try? stdoutP.fileHandleForReading.close()
            try? stderrP.fileHandleForReading.close()
            reportFailureOnIOQueue("Failed to launch transport: \(error.localizedDescription)")
            return
        }

        // Close child-side descriptors in parent immediately so EOF works reliably.
        try? stdinP.fileHandleForReading.close()
        try? stdoutP.fileHandleForWriting.close()
        try? stderrP.fileHandleForWriting.close()

        let pid = proc.processIdentifier
        var closedDuringLaunch = false
        stateLock.lock()
        if closed {
            closedDuringLaunch = true
        } else {
            childProcess = proc
            childPID = pid
        }
        stateLock.unlock()

        if closedDuringLaunch {
            if proc.isRunning { _ = Darwin.kill(pid, SIGKILL) }
            try? stdinP.fileHandleForWriting.close()
            try? stdoutP.fileHandleForReading.close()
            try? stderrP.fileHandleForReading.close()
            DispatchQueue.global(qos: .userInitiated).async {
                proc.waitUntilExit()
            }
            return
        }

        self.stdinPipe = stdinP
        self.stdoutPipe = stdoutP
        self.stderrPipe = stderrP

        let inFD = stdinP.fileHandleForWriting.fileDescriptor
        let outFD = stdoutP.fileHandleForReading.fileDescriptor
        let errFD = stderrP.fileHandleForReading.fileDescriptor

        configureNonBlocking(fd: inFD, suppressSigpipe: true)
        configureNonBlocking(fd: outFD, suppressSigpipe: false)
        configureNonBlocking(fd: errFD, suppressSigpipe: false)

        lastWriteProgress = ProcessInfo.processInfo.systemUptime

        setupWriteSourceOnIOQueue(fd: inFD, handle: stdinP.fileHandleForWriting)
        setupStdoutSourceOnIOQueue(fd: outFD, handle: stdoutP.fileHandleForReading)
        setupStderrSourceOnIOQueue(fd: errFD, handle: stderrP.fileHandleForReading)

        if let gate = initialGate {
            controlQueue.append(
                WireProtocol.encodeMediaGate(
                    mic: gate.mic,
                    video: gate.video,
                    playback: gate.playback,
                    generation: gate.generation
                )
            )
        }
        if let offerFrame = try? WireProtocol.encode(kind: .offer) {
            controlQueue.append(offerFrame)
        }
        scheduleWriteOnIOQueue()
    }

    private func configureNonBlocking(fd: Int32, suppressSigpipe: Bool) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        if suppressSigpipe {
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        }
    }

    private func setupWriteSourceOnIOQueue(fd: Int32, handle: FileHandle) {
        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainWritesOnIOQueue()
        }
        source.setCancelHandler {
            try? handle.close()
        }
        stdinWriteSource = source
        stdinWriteSuspended = true
    }

    private func setupStdoutSourceOnIOQueue(fd: Int32, handle: FileHandle) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.readStdoutOnIOQueue(fd: fd)
        }
        source.setCancelHandler {
            try? handle.close()
        }
        stdoutReadSource = source
        source.resume()
    }

    private func setupStderrSourceOnIOQueue(fd: Int32, handle: FileHandle) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.readStderrOnIOQueue(fd: fd)
        }
        source.setCancelHandler {
            try? handle.close()
        }
        stderrReadSource = source
        source.resume()
    }

    private func scheduleWriteOnIOQueue() {
        guard !isClosed, let source = stdinWriteSource else { return }
        if !hasPendingOutboundDataOnIOQueue() {
            return
        }
        if writePendingSince == nil {
            writePendingSince = ProcessInfo.processInfo.systemUptime
        }
        if stdinWriteSuspended {
            stdinWriteSuspended = false
            source.resume()
        }
    }

    private func hasPendingOutboundDataOnIOQueue() -> Bool {
        return currentWriteOffset < currentWriteBuffer.count ||
            !controlQueue.isEmpty ||
            !audioBacklog.isEmpty ||
            pendingVideoFrame != nil
    }

    private func loadNextWriteBufferOnIOQueue() -> Bool {
        if currentWriteOffset < currentWriteBuffer.count {
            return true
        }
        currentWriteBuffer.removeAll(keepingCapacity: true)
        currentWriteOffset = 0

        if !controlQueue.isEmpty {
            currentWriteBuffer = controlQueue.removeFirst()
            return true
        }
        if !audioBacklog.isEmpty {
            let chunk = audioBacklog
            audioBacklog.removeAll(keepingCapacity: true)
            if let frame = try? WireProtocol.encode(kind: .audio, payload: chunk) {
                currentWriteBuffer = frame
                return true
            }
        }
        if let video = pendingVideoFrame {
            pendingVideoFrame = nil
            currentWriteBuffer = video
            return true
        }
        return false
    }

    private func drainWritesOnIOQueue() {
        guard !isClosed, let pipe = stdinPipe else { return }
        let fd = pipe.fileHandleForWriting.fileDescriptor

        while loadNextWriteBufferOnIOQueue() {
            let remaining = currentWriteBuffer.count - currentWriteOffset
            let written: Int = currentWriteBuffer.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.write(fd, base.advanced(by: currentWriteOffset), remaining)
            }
            if written > 0 {
                currentWriteOffset += written
                lastWriteProgress = ProcessInfo.processInfo.systemUptime
                if currentWriteOffset >= currentWriteBuffer.count {
                    currentWriteBuffer.removeAll(keepingCapacity: true)
                    currentWriteOffset = 0
                }
            } else if written < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                    // Kernel pipe full; wait for next writable event.
                    return
                }
                reportFailureOnIOQueue("Transport IPC write failed (errno \(err))")
                return
            } else {
                return
            }
        }

        // Everything drained; suspend write source until more data arrives.
        writePendingSince = nil
        if let source = stdinWriteSource, !stdinWriteSuspended {
            stdinWriteSuspended = true
            source.suspend()
        }
    }

    private func readStdoutOnIOQueue(fd: Int32) {
        guard !isClosed else { return }
        var temp = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(fd, &temp, temp.count)
            if n > 0 {
                let chunk = Data(bytes: temp, count: n)
                do {
                    let frames = try decoder.append(chunk)
                    for frame in frames {
                        handleInboundFrameOnIOQueue(frame)
                        if isClosed || failureReported {
                            return
                        }
                    }
                } catch {
                    reportFailureOnIOQueue(error.localizedDescription)
                    return
                }
            } else if n == 0 {
                // EOF from child stdout.
                if !isClosed && !failureReported {
                    let hint = sanitizedStderrHintOnIOQueue()
                    let msg = hint.isEmpty
                        ? "Transport closed unexpectedly"
                        : "Transport closed unexpectedly: \(hint)"
                    reportFailureOnIOQueue(msg)
                }
                return
            } else {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                    return
                }
                reportFailureOnIOQueue("Transport IPC read failed (errno \(err))")
                return
            }
        }
    }

    private func readStderrOnIOQueue(fd: Int32) {
        guard !isClosed else { return }
        var temp = [UInt8](repeating: 0, count: 2048)
        while true {
            let n = Darwin.read(fd, &temp, temp.count)
            if n > 0 {
                stderrTail.append(contentsOf: temp[0..<n])
                if stderrTail.count > maxStderrTailBytes {
                    stderrTail.removeFirst(stderrTail.count - maxStderrTailBytes)
                }
            } else {
                if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    stderrReadSource?.cancel()
                    stderrReadSource = nil
                    stderrPipe = nil
                }
                return
            }
        }
    }

    private func handleInboundFrameOnIOQueue(_ frame: WireFrame) {
        switch frame.kind {
        case .offerSDP:
            guard let sdp = String(data: frame.payload, encoding: .utf8), !sdp.isEmpty else {
                reportFailureOnIOQueue("Received invalid UTF-8 SDP offer")
                return
            }
            callbacks.onOfferSDP(sdp)

        case .remoteEvent:
            callbacks.onEvent(frame.payload)

        case .remoteAudio:
            callbacks.onAudio(frame.payload)

        case .failure:
            let raw = String(data: frame.payload, encoding: .utf8) ?? "Transport failed"
            reportFailureOnIOQueue(raw)

        case .pong:
            lastPong = ProcessInfo.processInfo.systemUptime

        case .state:
            break

        case .offer, .answer, .mediaGate, .event, .audio, .videoNV12, .ping, .shutdown:
            reportFailureOnIOQueue("Unexpected outbound frame kind on inbound pipe")
        }
    }

    private func startHeartbeatOnIOQueue() {
        guard !heartbeatActive, !isClosed else { return }
        heartbeatActive = true
        lastPong = ProcessInfo.processInfo.systemUptime

        let interval = max(0.05, config.heartbeatInterval)
        let timer = DispatchSource.makeTimerSource(queue: ioQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.heartbeatTickOnIOQueue()
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func heartbeatTickOnIOQueue() {
        guard !isClosed, !failureReported else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastPong > config.heartbeatTimeout {
            reportFailureOnIOQueue("Transport heartbeat timed out")
            return
        }
        if let pendingSince = writePendingSince,
           now - max(pendingSince, lastWriteProgress) > config.writeStallTimeout {
            reportFailureOnIOQueue("Transport outbound pipe stalled")
            return
        }
        guard controlQueue.count < config.maxControlQueueCount else {
            reportFailureOnIOQueue("Transport control queue is full")
            return
        }
        pingSequence &+= 1
        controlQueue.append(WireProtocol.encodePing(sequence: pingSequence))
        scheduleWriteOnIOQueue()
    }

    private func handleProcessExitOnIOQueue(_ proc: Process) {
        guard !isClosed, !failureReported else { return }
        // Drain any final bytes already buffered in stdout/stderr before reporting failure.
        if let outPipe = stdoutPipe {
            readStdoutOnIOQueue(fd: outPipe.fileHandleForReading.fileDescriptor)
        }
        if let errPipe = stderrPipe {
            readStderrOnIOQueue(fd: errPipe.fileHandleForReading.fileDescriptor)
        }
        guard !isClosed, !failureReported else { return }
        let hint = sanitizedStderrHintOnIOQueue()
        let code = proc.terminationStatus
        let msg = hint.isEmpty
            ? "Transport exited unexpectedly (code \(code))"
            : "Transport exited unexpectedly (code \(code)): \(hint)"
        reportFailureOnIOQueue(msg)
    }

    private func sanitizedStderrHintOnIOQueue() -> String {
        guard !stderrTail.isEmpty else { return "" }
        let raw = String(decoding: stderrTail, as: UTF8.self)
        return ErrorSanitizer.sanitize(raw, limit: 140)
    }

    private func reportFailureOnIOQueue(_ rawMessage: String) {
        guard !isClosed, !failureReported else { return }
        failureReported = true
        let safe = ErrorSanitizer.sanitize(rawMessage)
        forceClose()
        callbacks.onFailure(safe)
    }

    private func teardownSourcesOnIOQueue() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        heartbeatActive = false

        if let writeSrc = stdinWriteSource {
            stdinWriteSource = nil
            if stdinWriteSuspended {
                stdinWriteSuspended = false
                writeSrc.resume()
            }
            writeSrc.cancel()
        } else if let pipe = stdinPipe {
            try? pipe.fileHandleForWriting.close()
        }

        if let outSrc = stdoutReadSource {
            stdoutReadSource = nil
            outSrc.cancel()
        } else if let pipe = stdoutPipe {
            try? pipe.fileHandleForReading.close()
        }

        if let errSrc = stderrReadSource {
            stderrReadSource = nil
            errSrc.cancel()
        } else if let pipe = stderrPipe {
            try? pipe.fileHandleForReading.close()
        }

        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        controlQueue.removeAll(keepingCapacity: false)
        audioBacklog.removeAll(keepingCapacity: false)
        pendingVideoFrame = nil
        currentWriteBuffer.removeAll(keepingCapacity: false)
        currentWriteOffset = 0
        stderrTail.removeAll(keepingCapacity: false)
    }
}
