import Foundation

/// Main-actor interface to Sightline's private ephemeral Python WebRTC transport peer.
///
/// All process I/O, framing, heartbeats, and reaping execute off the main thread.
/// Media gates start off (`mic: false, video: false, playback: false`) until `setMedia` is called.
@MainActor
public final class LiveBridge {
    private enum State {
        case idle
        case offering
        case offered
        case active
        case failed
        case closed
    }

    public var onEvent: ((Data) -> Void)?
    public var onAudio: ((Data) -> Void)?
    public var onFailure: ((String) -> Void)?

    private let pythonURL: URL
    private let scriptURL: URL
    private let configuration: LiveBridgeConfiguration

    private var state: State = .idle
    private var micEnabled = false
    private var videoEnabled = false
    private var playbackEnabled = false
    private var mediaGeneration: UInt32 = 0
    private var hasExplicitGate = false

    private var io: LiveBridgeIO?
    private var offerContinuation: CheckedContinuation<String, Error>?
    private var offerTimeoutTask: Task<Void, Never>?

    public init(python: URL, script: URL) {
        self.pythonURL = python
        self.scriptURL = script
        self.configuration = .default
    }

    internal init(python: URL, script: URL, configuration: LiveBridgeConfiguration) {
        self.pythonURL = python
        self.scriptURL = script
        self.configuration = configuration
    }

    deinit {
        // Non-isolated immediate kill+reap via Sendable IO handle if caller forgot close().
        io?.forceClose()
    }

    /// Launch the ephemeral Python peer and create an SDP offer.
    ///
    /// Cancelling the calling Task or calling `close()` immediately kills and reaps the child.
    public func offer() async throws -> String {
        try Task.checkCancellation()
        switch state {
        case .idle:
            break
        case .closed:
            throw LiveBridgeError.closed
        case .offering, .offered, .active, .failed:
            throw LiveBridgeError.invalidState("offer() may only be called once on an idle LiveBridge")
        }

        state = .offering

        let bridgeIO = LiveBridgeIO(
            python: pythonURL,
            script: scriptURL,
            configuration: configuration,
            callbacks: LiveBridgeIO.Callbacks(
                onOfferSDP: { [weak self] sdp in
                    Task { @MainActor [weak self] in
                        self?.handleOfferSDP(sdp)
                    }
                },
                onEvent: { [weak self] data in
                    Task { @MainActor [weak self] in
                        self?.handleRemoteEvent(data)
                    }
                },
                onAudio: { [weak self] pcm in
                    Task { @MainActor [weak self] in
                        self?.handleRemoteAudio(pcm)
                    }
                },
                onFailure: { [weak self] message in
                    Task { @MainActor [weak self] in
                        self?.handleTransportFailure(message)
                    }
                }
            )
        )
        self.io = bridgeIO

        let initialGate: (mic: Bool, video: Bool, playback: Bool, generation: UInt32)? =
            hasExplicitGate ? (micEnabled, videoEnabled, playbackEnabled, mediaGeneration) : nil
        let timeoutSeconds = configuration.offerTimeout

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                self.offerContinuation = continuation
                self.offerTimeoutTask = Task { @MainActor [weak self] in
                    let nanos = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: nanos)
                    guard !Task.isCancelled else { return }
                    self?.handleOfferTimeout()
                }
                bridgeIO.startAndRequestOffer(initialGate: initialGate)
            }
        } onCancel: {
            bridgeIO.forceClose()
            Task { @MainActor [weak self] in
                self?.handleOfferCancelled()
            }
        }
    }

    /// Supply the remote SDP answer returned by Swift's signaling layer.
    public func accept(answer: String) throws {
        switch state {
        case .offered:
            break
        case .closed:
            throw LiveBridgeError.closed
        case .idle, .offering, .active, .failed:
            throw LiveBridgeError.invalidState("accept(answer:) requires a completed offer()")
        }

        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LiveBridgeError.invalidAnswer("SDP answer must not be empty")
        }
        let data = Data(answer.utf8)
        guard data.count <= WireProtocol.maxControlBytes else {
            throw LiveBridgeError.invalidAnswer("SDP answer exceeds maximum size")
        }
        let frame = try WireProtocol.encode(kind: .answer, payload: data)
        state = .active
        io?.enqueueControl(frame, startHeartbeat: true)
    }

    /// Send a raw UTF-8 JSON event over the `oai-events` WebRTC data channel.
    public func send(event: Data) {
        guard state == .active || state == .offered else { return }
        guard !event.isEmpty, event.count <= WireProtocol.maxControlBytes else { return }
        guard let frame = try? WireProtocol.encode(kind: .event, payload: event) else { return }
        io?.enqueueControl(frame)
    }

    /// Send arbitrary-length mono 24 kHz PCM16LE microphone audio frames.
    /// Dropped immediately when microphone gate is off.
    public func send(audio: Data) {
        guard state == .active || state == .offered, micEnabled else { return }
        guard audio.count >= WireProtocol.audioBytesPerSample,
              audio.count <= WireProtocol.maxAudioBytes else {
            return
        }
        io?.enqueueAudio(audio)
    }

    /// Send tightly packed NV12 video pixels (`width * height * 3 / 2` bytes).
    /// Dropped immediately when video gate is off or dimensions are invalid.
    public func send(nv12: Data, width: Int, height: Int) {
        guard state == .active || state == .offered, videoEnabled else { return }
        guard let frame = WireProtocol.encodeVideoNV12(
            width: width,
            height: height,
            generation: mediaGeneration,
            nv12: nv12
        ) else {
            return
        }
        io?.enqueueVideoFrame(frame)
    }

    /// Update media privacy gates atomically. Purges disabled buffers immediately and
    /// detaches/re-attaches the WebRTC video sender when video pauses or resumes.
    public func setMedia(mic: Bool, video: Bool, playback: Bool) {
        guard state != .closed && state != .failed else { return }
        guard !hasExplicitGate || micEnabled != mic || videoEnabled != video ||
                playbackEnabled != playback else { return }
        // Video generations fence window pixels. An audio-only change must not
        // lose the only frame of a static window or restart the H.264 encoder.
        if videoEnabled != video { mediaGeneration &+= 1 }
        hasExplicitGate = true
        micEnabled = mic
        videoEnabled = video
        playbackEnabled = playback
        io?.enqueueMediaGate(
            mic: mic,
            video: video,
            playback: playback,
            generation: mediaGeneration
        )
    }

    /// Immediately kill and reap the child process and suppress all future callbacks.
    public func close() {
        guard state != .closed else { return }
        state = .closed
        micEnabled = false
        videoEnabled = false
        playbackEnabled = false
        mediaGeneration &+= 1

        offerTimeoutTask?.cancel()
        offerTimeoutTask = nil

        if let cont = offerContinuation {
            offerContinuation = nil
            cont.resume(throwing: LiveBridgeError.closed)
        }

        let currentIO = io
        io = nil
        currentIO?.forceClose()
    }

    /// Internal hook for tests to verify child process termination/reaping.
    internal var childProcessID: pid_t {
        io?.activePID ?? 0
    }

    // MARK: - MainActor Event Delivery

    private func handleOfferSDP(_ sdp: String) {
        guard state == .offering else { return }
        offerTimeoutTask?.cancel()
        offerTimeoutTask = nil
        state = .offered
        if let cont = offerContinuation {
            offerContinuation = nil
            cont.resume(returning: sdp)
        }
    }

    private func handleOfferTimeout() {
        guard state == .offering else { return }
        offerTimeoutTask = nil
        state = .failed
        let currentIO = io
        io = nil
        currentIO?.forceClose()
        if let cont = offerContinuation {
            offerContinuation = nil
            cont.resume(throwing: LiveBridgeError.offerTimeout)
        }
        onFailure?(ErrorSanitizer.sanitize(LiveBridgeError.offerTimeout.localizedDescription))
    }

    private func handleOfferCancelled() {
        guard state == .offering else { return }
        offerTimeoutTask?.cancel()
        offerTimeoutTask = nil
        state = .closed
        let currentIO = io
        io = nil
        currentIO?.forceClose()
        if let cont = offerContinuation {
            offerContinuation = nil
            cont.resume(throwing: CancellationError())
        }
    }

    private func handleRemoteEvent(_ data: Data) {
        guard state == .active || state == .offered else { return }
        onEvent?(data)
    }

    private func handleRemoteAudio(_ pcm: Data) {
        guard state == .active, playbackEnabled else { return }
        guard !pcm.isEmpty else { return }
        onAudio?(pcm)
    }

    private func handleTransportFailure(_ message: String) {
        guard state != .closed && state != .failed else { return }
        let wasOffering = (state == .offering)
        state = .failed
        micEnabled = false
        videoEnabled = false
        playbackEnabled = false

        offerTimeoutTask?.cancel()
        offerTimeoutTask = nil

        let currentIO = io
        io = nil
        currentIO?.forceClose()

        let safe = ErrorSanitizer.sanitize(message)
        if wasOffering, let cont = offerContinuation {
            offerContinuation = nil
            cont.resume(throwing: LiveBridgeError.transportFailed(safe))
        }
        onFailure?(safe)
    }
}
