import Darwin
import Foundation

/// Abstraction over `t3 mcp url --json` discovery for testability.
internal protocol T3EndpointDiscovering: Sendable {
    func discoverEndpoint(timeout: TimeInterval) async throws -> T3Endpoint
}

/// Runs `t3 mcp url --json` directly via `Process` (never via a shell), validates the returned endpoint,
/// and never leaks raw URLs or credentials in error messages.
internal final class T3CLIEndpointDiscoverer: T3EndpointDiscovering {
    private static let maxOutputBytes = 65_536
    private static let postExitDrainGraceSeconds: TimeInterval = 0.15
    private static let killEscalationGraceSeconds: TimeInterval = 0.2

    private let explicitExecutablePath: String?
    private let environment: [String: String]

    init(
        executablePath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.explicitExecutablePath = executablePath
        self.environment = environment
    }

    func discoverEndpoint(timeout: TimeInterval) async throws -> T3Endpoint {
        if Task.isCancelled {
            throw T3Error.authorizationCancelled
        }
        let executableURL = try resolveExecutableURL()
        let output = try await runProcess(
            executableURL: executableURL,
            arguments: ["mcp", "url", "--json", "--log-level", "none"],
            timeout: timeout
        )

        guard output.terminationStatus == 0 else {
            throw T3Error.discoveryFailed(
                reason: "t3 mcp url exited with status \(output.terminationStatus)."
            )
        }
        if output.truncated {
            throw T3Error.discoveryFailed(reason: "Discovery command output exceeded maximum allowed size.")
        }

        return try Self.parseDiscoveryJSON(output.stdout)
    }

    internal static func parseDiscoveryJSON(_ data: Data) throws -> T3Endpoint {
        guard !data.isEmpty else {
            throw T3Error.discoveryFailed(reason: "Discovery command returned empty output.")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw T3Error.discoveryFailed(reason: "Discovery command did not return a JSON object.")
        }
        guard let urlString = object["url"] as? String, !urlString.isEmpty else {
            throw T3Error.discoveryFailed(reason: "Discovery JSON did not include a valid 'url' field.")
        }
        let isConnect = (object["connect"] as? Bool) ?? false
        return try T3EndpointPolicy.validateMCPEndpoint(urlString: urlString, isT3Connect: isConnect)
    }

    private func resolveExecutableURL() throws -> URL {
        let fileManager = FileManager.default
        if let explicit = explicitExecutablePath {
            guard fileManager.isExecutableFile(atPath: explicit) else {
                throw T3Error.cliNotFound
            }
            return URL(fileURLWithPath: explicit)
        }

        var candidates: [String] = []
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where dir.hasPrefix("/") {
                candidates.append(String(dir) + "/t3")
            }
        }
        let home = environment["HOME"] ?? NSHomeDirectory()
        candidates.append(contentsOf: [
            home + "/.local/bin/t3",
            "/opt/homebrew/bin/t3",
            "/usr/local/bin/t3",
        ])

        var seen = Set<String>()
        for path in candidates where seen.insert(path).inserted {
            if fileManager.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        throw T3Error.cliNotFound
    }

    private struct ProcessOutput: Sendable {
        let terminationStatus: Int32
        let stdout: Data
        let truncated: Bool
    }

    private func runProcess(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessOutput {
        // Discovery only needs the local runtime directory and the CLI's
        // interpreter. Never forward API keys, DYLD overrides or shell hooks.
        let home = environment["HOME"] ?? NSHomeDirectory()
        let path = [executableURL.deletingLastPathComponent().path, home + "/.local/bin",
                    "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        var env = ["HOME": home, "PATH": path.joined(separator: ":"), "LANG": "en_US.UTF-8"]
        for key in ["T3CODE_HOME", "TMPDIR"] {
            if let value = environment[key], value.hasPrefix("/") { env[key] = value }
        }
        let runner = ProcessRunnerBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                runner.start(
                    executableURL: executableURL,
                    arguments: arguments,
                    environment: env,
                    timeout: timeout,
                    maxOutputBytes: Self.maxOutputBytes,
                    continuation: continuation
                )
            }
        } onCancel: {
            runner.cancel()
        }
    }

    /// Coordinates `Process` launch, non-blocking stdout reads, bounded post-exit drain, wall-clock timeout,
    /// cancellation, and SIGTERM -> SIGKILL escalation without late starts, orphaned processes, or pipe-EOF hangs.
    private final class ProcessRunnerBox: @unchecked Sendable {
        private let ioQueue = DispatchQueue(label: "com.sightline.t3kit.cli.discovery", qos: .userInitiated)
        private let lock = NSLock()

        private var continuation: CheckedContinuation<ProcessOutput, Error>?
        private var process: Process?
        private var completed = false
        private var cancelled = false

        // Accessed exclusively on `ioQueue` once initialized
        private var stdoutData = Data()
        private var stdoutTruncated = false
        private var stdoutFinished = false
        private var processExited = false
        private var exitStatus: Int32 = -1
        private var readSource: DispatchSourceRead?
        private var timeoutTimer: DispatchSourceTimer?
        private var drainTimer: DispatchSourceTimer?

        func start(
            executableURL: URL,
            arguments: [String],
            environment: [String: String],
            timeout: TimeInterval,
            maxOutputBytes: Int,
            continuation: CheckedContinuation<ProcessOutput, Error>
        ) {
            let shouldAbort = lock.withLock { () -> Bool in
                if cancelled || completed {
                    return true
                }
                self.continuation = continuation
                return false
            }
            if shouldAbort {
                continuation.resume(throwing: T3Error.authorizationCancelled)
                return
            }

            ioQueue.async { [self] in
                self.launchOnIOQueue(
                    executableURL: executableURL,
                    arguments: arguments,
                    environment: environment,
                    timeout: max(0.05, timeout),
                    maxOutputBytes: maxOutputBytes
                )
            }
        }

        func cancel() {
            let (cont, runningProc): (CheckedContinuation<ProcessOutput, Error>?, Process?) = lock.withLock {
                cancelled = true
                let proc = process
                guard !completed else {
                    return (nil, proc)
                }
                completed = true
                let c = continuation
                continuation = nil
                return (c, proc)
            }

            cont?.resume(throwing: T3Error.authorizationCancelled)
            if let runningProc {
                terminateWithEscalation(runningProc)
            }

            ioQueue.async { [self] in
                self.cleanupResourcesOnIOQueue()
            }
        }

        private func launchOnIOQueue(
            executableURL: URL,
            arguments: [String],
            environment: [String: String],
            timeout: TimeInterval,
            maxOutputBytes: Int
        ) {
            let stdoutPipe = Pipe()
            let readHandle = stdoutPipe.fileHandleForReading
            let writeHandle = stdoutPipe.fileHandleForWriting
            let readFD = readHandle.fileDescriptor

            let flags = fcntl(readFD, F_GETFL)
            if flags >= 0 {
                _ = fcntl(readFD, F_SETFL, flags | O_NONBLOCK)
            }

            let proc = Process()
            proc.executableURL = executableURL
            proc.arguments = arguments
            proc.environment = environment
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = stdoutPipe
            proc.standardError = FileHandle.nullDevice

            proc.terminationHandler = { [weak self] finishedProc in
                guard let self else { return }
                let status = finishedProc.terminationStatus
                self.ioQueue.async {
                    self.handleProcessExitOnIOQueue(status: status, readFD: readFD, maxOutputBytes: maxOutputBytes)
                }
            }

            // Atomically check cancellation and spawn under lock so a cancelled task can NEVER launch late
            // or miss terminating a just-launched process.
            let launchResult: Result<Void, Error> = lock.withLock {
                if cancelled || completed {
                    return .failure(T3Error.authorizationCancelled)
                }
                do {
                    try proc.run()
                    self.process = proc
                    return .success(())
                } catch {
                    return .failure(T3Error.discoveryFailed(reason: "Failed to launch t3 process."))
                }
            }

            // Close parent's copy of the write end immediately so EOF is visible when the child exits.
            try? writeHandle.close()

            switch launchResult {
            case .failure(let error):
                try? readHandle.close()
                finishOnce(.failure(error))
                return
            case .success:
                break
            }

            // Set up non-blocking read source; `readHandle` is closed cleanly in `setCancelHandler`.
            let source = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: ioQueue)
            self.readSource = source
            source.setEventHandler { [weak self] in
                self?.drainStdoutOnIOQueue(readFD: readFD, maxOutputBytes: maxOutputBytes)
            }
            source.setCancelHandler {
                try? readHandle.close()
            }

            // Wall-clock timeout timer: immediately completes with `.discoveryTimedOut` and escalates kill.
            let timer = DispatchSource.makeTimerSource(queue: ioQueue)
            self.timeoutTimer = timer
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.cleanupResourcesOnIOQueue()
                let runningProc = self.lock.withLock { self.process }
                self.finishOnce(.failure(T3Error.discoveryTimedOut))
                if let runningProc {
                    self.terminateWithEscalation(runningProc)
                }
            }

            source.resume()
            timer.resume()
        }

        private func drainStdoutOnIOQueue(readFD: Int32, maxOutputBytes: Int) {
            guard !stdoutFinished else { return }
            guard !lock.withLock({ completed }) else {
                cleanupResourcesOnIOQueue()
                return
            }
            var buffer = [UInt8](repeating: 0, count: 4_096)

            while true {
                let bytesRead = Darwin.read(readFD, &buffer, buffer.count)
                if bytesRead > 0 {
                    let remaining = maxOutputBytes - stdoutData.count
                    if bytesRead > remaining {
                        if remaining > 0 {
                            stdoutData.append(contentsOf: buffer[0..<remaining])
                        }
                        stdoutTruncated = true
                        markStdoutFinishedOnIOQueue()
                        return
                    }
                    stdoutData.append(contentsOf: buffer[0..<bytesRead])
                } else if bytesRead == 0 {
                    markStdoutFinishedOnIOQueue()
                    return
                } else {
                    let err = errno
                    if err == EAGAIN || err == EWOULDBLOCK {
                        return
                    }
                    if err == EINTR {
                        continue
                    }
                    markStdoutFinishedOnIOQueue()
                    return
                }
            }
        }

        private func markStdoutFinishedOnIOQueue() {
            stdoutFinished = true
            cancelReadSourceOnIOQueue()
            if processExited {
                completeFromExitOnIOQueue()
            }
        }

        private func handleProcessExitOnIOQueue(status: Int32, readFD: Int32, maxOutputBytes: Int) {
            guard !lock.withLock({ completed }) else {
                cleanupResourcesOnIOQueue()
                return
            }
            processExited = true
            exitStatus = status

            if !stdoutFinished {
                drainStdoutOnIOQueue(readFD: readFD, maxOutputBytes: maxOutputBytes)
            }

            if stdoutFinished {
                completeFromExitOnIOQueue()
                return
            }

            // Parent exited, but a descendant may still hold the stdout pipe open.
            // Wait at most a short bounded grace window for EOF so we never hang indefinitely on pipe EOF.
            let drain = DispatchSource.makeTimerSource(queue: ioQueue)
            self.drainTimer = drain
            drain.schedule(deadline: .now() + T3CLIEndpointDiscoverer.postExitDrainGraceSeconds)
            drain.setEventHandler { [weak self] in
                guard let self else { return }
                self.markStdoutFinishedOnIOQueue()
            }
            drain.resume()
        }

        private func completeFromExitOnIOQueue() {
            cleanupResourcesOnIOQueue()
            let output = ProcessOutput(
                terminationStatus: exitStatus,
                stdout: stdoutData,
                truncated: stdoutTruncated
            )
            finishOnce(.success(output))
        }

        private func cancelReadSourceOnIOQueue() {
            if let source = readSource {
                readSource = nil
                source.cancel()
            }
        }

        private func cleanupResourcesOnIOQueue() {
            stdoutFinished = true
            if let timer = timeoutTimer {
                timeoutTimer = nil
                timer.cancel()
            }
            if let drain = drainTimer {
                drainTimer = nil
                drain.cancel()
            }
            cancelReadSourceOnIOQueue()
        }

        private func terminateWithEscalation(_ proc: Process) {
            let pid = proc.processIdentifier
            guard pid > 0, proc.isRunning else { return }
            _ = Darwin.kill(pid, SIGTERM)
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + T3CLIEndpointDiscoverer.killEscalationGraceSeconds
            ) {
                if proc.isRunning {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }

        private func finishOnce(_ result: Result<ProcessOutput, Error>) {
            let cont = lock.withLock { () -> CheckedContinuation<ProcessOutput, Error>? in
                guard !completed else { return nil }
                completed = true
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(with: result)
        }
    }
}
