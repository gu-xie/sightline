import Foundation
import MediaKit
import SightlineCore

extension Coordinator {
    func toggleLive() {
        switch state.live {
        case .connecting, .standby, .live:
            if state.dictation != .idle { cancelDictation(resume: false) }
            stopLive()
        case .closing: return
        case .off:
            guard state.dictation == .idle else {
                alert("Finish dictation before starting Live.")
                return
            }
            startLive()
        }
    }

    func startWithoutThreadTools() {
        guard requestProblem?.rejectedTools == true, !state.isBusy else { return }
        startLive(includeThreadTools: false)
    }

    private func startLive(sharing selection: CaptureWindow? = nil, includeThreadTools: Bool = true) {
        guard preflight(reserve: LiveMeter.initialization), let epoch = state.startLive() else { return }
        let options = LiveConfiguration(router: preferences.router, standby: preferences.standby,
                                        tools: includeThreadTools ? hub.tools : [])
        liveMilestones = []
        readyCuePending = preferences.readySound
        liveTools = Set(options.tools)
        standbyOnStart = options.standby > 0
        awaitingFirstWake = standbyOnStart
        pendingContext = nil
        windowQueryID = UUID()
        windowChoices = []
        close(.windows)
        window = selection
        hasShared = false
        warned = false
        captions = ""
        context = nil
        announced = []
        delegations = Delegations()
        pendingBatches = []
        quietUntil = runtime.now() + 1.2
        log("Connecting to Live · \(options.router.label)", "antenna.radiowaves.left.and.right")
        let transport = runtime.makeBridge()
        bridge = transport
        transport.onEvent = { [weak self] data in self?.receive(data, epoch: epoch) }
        transport.onAudio = { [weak self] data in
            guard let self, self.state.liveEpoch == epoch, self.state.allowsPlayback else { return }
            self.runtime.microphone.play(data)
            if LocalChecks.peak(data) >= 0.0125 {
                let now = self.runtime.now()
                self.liveSignal.replyAudio(at: now)
                self.refreshLiveSignal(at: now)
                self.liveMilestone("Reply audio received", "speaker.wave.2")
            }
        }
        transport.onFailure = { [weak self] _ in
            guard let self, self.state.liveEpoch == epoch, self.state.live != .off else { return }
            if self.state.live == .closing { self.finalize(epoch); return }
            let starting = self.state.live == .connecting
            self.stopLive()
            // A failed peer cannot deliver session.closed or a final meter.
            self.finalize(epoch)
            self.alert(starting ? "Couldn’t start Live. Check the packaged transport and network." :
                       "The WebRTC connection ended. Check the network and start again.")
        }
        startupTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(40))
            guard !Task.isCancelled, let self, self.state.liveEpoch == epoch, self.state.live == .connecting else { return }
            self.stopLive()
            self.alert("Live connection timed out. Check your network.")
        }
        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                let key = try await runtime.readKey()
                try Task.checkCancellation()
                let offer = try await transport.offer()
                try Task.checkCancellation()
                guard state.liveEpoch == epoch, state.live == .connecting else { return }
                began = Date()
                lastLedgerWrite = runtime.now()
                let initial = LiveMeter(router: options.router, at: lastLedgerWrite, standby: options.standby > 0)
                try ledger.save(initial.record)
                meter = initial
                let answer = try await runtime.api.connect(offer: offer, configuration: options, key: key)
                try Task.checkCancellation()
                guard state.liveEpoch == epoch, state.live == .connecting else { return }
                try transport.accept(answer: answer)
            } catch {
                guard !Task.isCancelled, state.liveEpoch == epoch, state.live == .connecting else { return }
                if let service = error as? ServiceError {
                    if service.explicitlyRejected, let reservation = meter?.record {
                        voidReservation(reservation)
                        meter = nil
                    }
                    if service == .unauthorized { hasKey = false }
                }
                if error is LedgerError { storageFailed() }
                stopLive()
                if case .invalidRequest(let problem) = error as? ServiceError {
                    showRejection(problem)
                } else if let service = error as? ServiceError, service == .denied {
                    alert("OpenAI denied access. Check GPT-Live and \(options.router.displayName) access for your API project.")
                } else {
                    alert(error is ServiceError || error is KeyVault.Failure ? error.localizedDescription :
                            "Couldn’t start Live. Check the packaged transport and network.")
                }
            }
        }
    }

    func stopLive() {
        let connected = state.live.connected
        let epoch = state.liveEpoch
        guard state.stopLive() else { return }
        readyCuePending = false
        resetLiveInput()
        // Close all media gates synchronously before waiting for final remote usage.
        applyGates()
        if state.dictation == .idle { stopMic() }
        runtime.screen.stop()
        shareTask?.cancel()
        connectTask?.cancel()
        startupTimer?.cancel()
        tickTask?.cancel()
        toolTask?.cancel()
        toolTask = nil
        pendingBatches = []
        hub.resolve(false)
        close(.review)
        windowQueryID = UUID()
        windowChoices = []
        pendingContext = nil
        window = nil
        close(.windows)
        captions = ""
        log("Live capture stopped", "stop.circle")
        if !connected { finalize(epoch); return }
        let grace = runtime.closeGrace
        closeTask = Task { [weak self] in
            try? await Task.sleep(for: grace)
            if !Task.isCancelled { self?.finalize(epoch) }
        }
        send(["type":"session.close"])
    }

    func finalize(_ epoch: UInt64) {
        guard epoch == state.liveEpoch, state.live == .closing else { return }
        closeTask?.cancel()
        bridge?.onEvent = nil
        bridge?.onAudio = nil
        bridge?.onFailure = nil
        bridge?.close()
        bridge = nil
        if let record = meter?.record { persist(record) }
        meter = nil
        state.closed(epoch)
        liveTools = []
        context = nil
        hasShared = false
        delegations = Delegations()
        if issue == nil { toast("Live stopped", "stop.circle.fill") }
    }

    func applyGates() {
        bridge?.setMedia(mic: state.allowsLiveInput, video: state.allowsVideo, playback: state.allowsPlayback)
        meter?.tick(at: runtime.now(), active: state.live == .live, sharing: state.allowsVideo)
    }

    func toggleMute() {
        guard state.live.connected, state.dictation == .idle else { return }
        state.toggleMute()
        resetLiveInput()
        runtime.microphone.setInputMuted(state.muted)
        if state.muted { hub.resolve(false); close(.review) }
        applyGates()
        log(state.muted ? "Live microphone muted" : "Live microphone resumed", state.muted ? "mic.slash" : "mic")
    }

    func tick() {
        guard state.live.connected else { return }
        let now = runtime.now()
        meter?.tick(at: now, active: state.live == .live, sharing: state.allowsVideo)
        if state.allowsLiveInput {
            refreshLiveSignal(at: now)
            if liveSignal.inputGap(at: now) >= 10 {
                stopLive()
                alert("Live stopped. No microphone data for 10 seconds. Check Sound → Input and try Test locally.")
                return
            }
        }
        if now - lastLedgerWrite >= 5, let record = meter?.record {
            lastLedgerWrite = now
            do { try ledger.save(record) } catch { storageFailed() }
            checkPermissions()
        }
        guard !stopIfOverBudget() else { return }
        if !warned, currentCost >= budget(preferences.sessionLimit) * 8 / 10 ||
            today.total >= budget(preferences.dailyLimit) * 8 / 10 {
            warned = true
            toast("80% of your budget used", "dollarsign.circle")
        }
        deliverUpdates()
    }

    private func stopIfOverBudget() -> Bool {
        guard state.live.connected, !ledgerHealthy || budgetReached else { return false }
        stopEverything()
        if ledgerHealthy { alert("Budget reached. Capture stopped. Pending charges may still settle.") }
        return true
    }

    func chooseWindow() {
        if checks != nil { open(.checks); return }
        guard !shouldStopForPrivacy, state.dictation == .idle, !state.sharing,
              !state.screenStarting, state.live == .off || state.live.connected else { return }
        guard permissions.screen else {
            issue = "Allow Screen Recording, then choose a window again."
            requestPermission(.screen)
            return
        }
        let query = UUID()
        windowQueryID = query
        loadingWindows = true
        windowChoices = []
        open(.windows)
        Task {
            defer { if windowQueryID == query { loadingWindows = false } }
            do {
                let result = try await runtime.windows()
                if windowQueryID == query { windowChoices = result }
            } catch {
                if windowQueryID == query { alert("Couldn’t list windows. Check Screen Recording permission.") }
            }
        }
    }

    func selectWindow(_ selected: CaptureWindow) {
        guard !shouldStopForPrivacy, permissions.screen, state.dictation == .idle,
              !state.sharing, !state.screenStarting,
              windowChoices.contains(where: { $0.id == selected.id }) else { return }
        windowQueryID = UUID()
        windowChoices = []
        close(.windows)
        if state.live == .off {
            // Only the explicit Start & Share button can preselect a window.
            // Failed starts, dismissed pickers and later shortcuts stay audio-only.
            startLive(sharing: selected)
        } else if state.live.connected {
            window = selected
            startScreen()
        }
    }

    func startScreen() {
        guard !shouldStopForPrivacy, permissions.screen, let selected = window,
              let epoch = state.beginShare() else { return }
        let live = state.liveEpoch
        runtime.screen.onFailure = { [weak self] _ in
            guard let self, self.state.screenEpoch == epoch else { return }
            self.pauseScreen()
            self.window = nil
            self.alert("Sharing stopped. Check that the selected window is open and visible.")
        }
        runtime.screen.onFrame = { [weak self] frame, width, height in
            guard let self, self.state.liveEpoch == live, self.state.screenEpoch == epoch else { return }
            if self.state.screenStarting { self.screenReady(epoch) }
            guard self.state.allowsVideo else { return }
            self.bridge?.send(nv12: frame, width: width, height: height)
        }
        shareTask = Task { [weak self] in
            guard let self, state.screenEpoch == epoch, !Task.isCancelled else { return }
            do {
                try await runtime.screen.start(window: selected, fps: preferences.fps)
                if state.screenEpoch == epoch, state.screenStarting { screenReady(epoch) }
            } catch {
                guard !Task.isCancelled, state.screenEpoch == epoch else { return }
                pauseScreen()
                window = nil
                alert("Couldn’t share that window. Choose it again to retry.")
            }
        }
    }

    private func screenReady(_ epoch: UInt64) {
        state.screenReady(epoch)
        guard state.allowsVideo else { return }
        applyGates()
        hasShared = true
        log("Window sharing started", "macwindow")
        toast("Sharing \(window?.appName ?? "window")", "macwindow")
        appendContext("A window is now shared. Only refer to the newly received frames as current.")
    }

    func pauseScreen() {
        state.pauseVideo()
        applyGates()
        runtime.screen.onFrame = nil
        runtime.screen.onFailure = nil
        shareTask?.cancel()
        runtime.screen.stop()
        log("Window sharing paused", "eye.slash")
        appendContext("Video is paused. Past images are historical. Do not claim current visual access.")
    }

    func receive(_ data: Data, epoch: UInt64) {
        guard epoch == state.liveEpoch, state.live != .off, data.count <= 262_144,
              let event = try? JSONSerialization.jsonObject(with: data) as? JSONObject,
              let type = event["type"] as? String else { return }
        if let usage = event["usage"] as? JSONObject, type == "session.usage.updated" || type == "session.closed" {
            meter?.tick(at: runtime.now(), active: state.live == .live, sharing: state.allowsVideo)
            meter?.reconcile(usage, final: type == "session.closed")
            if type != "session.closed", stopIfOverBudget() { return }
        }
        if type == "session.closed" {
            if state.live != .closing { stopLive(); alert("The remote session ended.") }
            finalize(epoch)
            return
        }
        // Some servers begin producing inference events on the initial wake
        // without a separate resumed notification. Never infer a subsequent wake
        // from a delayed response to a pre-standby request.
        if awaitingFirstWake, state.live == .standby,
           type == "session.input_transcript.delta" || type == "session.output_transcript.delta" ||
           type == "session.delegation.created" || type == "response.event" {
            setStandby(false, epoch: epoch)
        }
        if type == "response.event", let nested = event["event"] as? JSONObject {
            handleResponse(nested, delegation: event["delegation_id"] as? String ?? "", epoch: epoch)
            return
        }
        guard state.live != .closing else { return }
        switch type {
        case "session.started", "session.resumed":
            if type == "session.resumed", state.live.connected {
                setStandby(false, epoch: epoch)
                return
            }
            guard state.live == .connecting else { return }
            startupTimer?.cancel()
            awaitingFirstWake = standbyOnStart && type == "session.started"
            state.connected(epoch, standby: awaitingFirstWake)
            do { try startMic(voice: true) } catch {
                stopLive()
                alert("Live couldn’t start voice processing. Check the audio device.")
                return
            }
            applyGates()
            log("Live connected", "waveform")
            if window != nil { startScreen() }
            tickTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self, self.state.liveEpoch == epoch, self.state.live.connected else { return }
                    self.tick()
                }
            }
        case "session.paused":
            setStandby(true, epoch: epoch)
        case "session.delegation.created":
            let delegation = event["delegation"] as? JSONObject
            if state.allowsPlayback, let id = (delegation?["response_id"] ?? event["response_id"]) as? String {
                liveSignal.beganResponse(id)
                refreshLiveSignal(at: runtime.now())
            }
        case "session.input_transcript.delta", "session.output_transcript.delta":
            quietUntil = runtime.now() + 1.5
            guard state.allowsPlayback, let delta = event["delta"] as? String, !delta.isEmpty else { return }
            let now = runtime.now()
            if type.hasPrefix("session.output") {
                liveSignal.replyText(at: now)
                captions = String((captions + delta).suffix(420))
            } else if state.allowsLiveInput, !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                liveSignal.heard(at: now)
                liveMilestone("Speech recognized by Live", "waveform")
            }
            refreshLiveSignal(at: now)
        case "session.usage.updated":
            if let window = event["context_window"] as? JSONObject, let ratio = window["usage_ratio"] as? Double {
                if let context, context > 0.75 && ratio < context - 0.4 {
                    appendContext("Context refreshed. \(state.sharing ? "One window is shared." : "No current video.") List threads again before acting.")
                }
                context = min(1, max(0, ratio))
            }
        case "error":
            let error = event["error"] as? JSONObject
            let code = error?["code"] as? String
            hub.resolve(false)
            close(.review)
            if state.live == .connecting || code == "responses_validation_failed" {
                let backend = liveRouter.displayName
                stopLive()
                alert("Live rejected the configuration. Check \(backend) access and tools in Settings → Live.")
            } else {
                // A rejected command is not a disconnection. Remain visibly live
                // until a session.closed event, transport failure or explicit stop.
                alert("A Live request failed. The session is still connected.")
            }
        default: break
        }
    }

    private func handleResponse(_ event: JSONObject, delegation: String, epoch: UInt64) {
        let kind = event["type"] as? String ?? ""
        let response = event["response"] as? JSONObject
        let id = response?["id"] as? String ?? event["response_id"] as? String ?? ""
        if kind == "response.created", state.allowsPlayback {
            liveSignal.beganResponse(id)
            refreshLiveSignal(at: runtime.now())
            liveMilestone("\(liveRouter.label) received a request", "sparkles")
        }
        let status = response?["status"] as? String
        let failed = kind == "response.failed" || kind == "response.incomplete" ||
            (kind == "response.done" && (status == "failed" || status == "incomplete"))
        if ["response.completed", "response.done", "response.incomplete", "response.failed", "response.cancelled"].contains(kind) {
            liveSignal.endedResponse(id)
            refreshLiveSignal(at: runtime.now())
            let expectsUsage = kind != "response.failed" && kind != "response.cancelled" &&
                status != "failed" && status != "cancelled"
            meter?.response(id: id, usage: response?["usage"] as? JSONObject, expectsUsage: expectsUsage)
            if stopIfOverBudget() { return }
        }
        guard state.live.connected else { return }
        if failed {
            hub.resolve(false)
            close(.review)
            let help = liveTools.isEmpty ? "Check access and usage in your OpenAI project." :
                "Check T3 before repeating an action."
            alert("\(liveRouter.displayName) couldn’t finish. " + help)
        }
        guard let batch = delegations.receive(delegation: delegation, event: event) else { return }
        pendingBatches.append(batch)
        if toolTask != nil { return }
        toolTask = Task { [weak self] in
            guard let self else { return }
            defer { if epoch == state.liveEpoch { toolTask = nil } }
            while !pendingBatches.isEmpty && !Task.isCancelled && state.liveEpoch == epoch && state.live.connected {
                let next = pendingBatches.removeFirst()
                for call in next.calls {
                    let output = await hub.execute(call, preferences: preferences) { [weak self] in
                        guard let self else { return false }
                        guard let tool = VoiceTool(rawValue: call.name), self.liveTools.contains(tool) else { return false }
                        return self.state.liveEpoch == epoch && self.state.allowsTools && !self.budgetReached
                    }
                    guard !Task.isCancelled, epoch == state.liveEpoch, state.live.connected else { return }
                    close(.review)
                    send(call.output(output))
                    log(output["error"] == nil ? "T3 request handled" : "T3 request declined or unavailable", "terminal")
                }
            }
            guard !Task.isCancelled, epoch == state.liveEpoch, state.live.connected, !stopIfOverBudget() else { return }
            // Finish all pending outputs, including any queued during a local
            // confirmation sheet, before requesting one backend continuation.
            send(["type":"response.create", "event_id":UUID().uuidString])
        }
    }

    func deliverUpdates() {
        guard state.allowsTools, !liveTools.isEmpty, quietUntil <= runtime.now(), toolTask == nil else { return }
        func updateKey(_ item: ThreadOperation) -> String { item.id.uuidString + item.stage.rawValue }
        let updates = hub.unread.filter { !announced.contains(updateKey($0)) }
        guard !updates.isEmpty else { return }
        let waiting = updates.filter { $0.stage == .waiting }.count
        let summary = "T3 has \(updates.count) new thread updates, \(waiting) waiting for review. See the dashboard."
        send(["type":"session.commentary.append", "event_id":UUID().uuidString, "delegation_id":NSNull(), "content":summary])
        announced.formUnion(updates.map(updateKey))
    }

    private func setStandby(_ standby: Bool, epoch: UInt64) {
        guard state.live.connected else { return }
        awaitingFirstWake = false
        if standby { hub.resolve(false); close(.review) }
        state.setStandby(standby, epoch: epoch)
        quietUntil = runtime.now() + 1.5
        applyGates()
        if !standby, let pending = pendingContext { appendContext(pending) }
        log(standby ? "Listening for speech" : "Live resumed", "ear")
    }

    private func appendContext(_ text: String) {
        if state.live == .standby { pendingContext = text; return }
        guard state.live == .live else { return }
        pendingContext = nil
        send(["type":"session.thinking.append", "event_id":UUID().uuidString, "delegation_id":NSNull(), "content":text])
    }

    private func send(_ object: JSONObject) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        bridge?.send(event: data)
    }
}
