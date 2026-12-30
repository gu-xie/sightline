import AppKit
import SightlineCore

extension Coordinator {
    func toggleDictation() {
        switch state.dictation {
        case .idle: startDictation()
        case .listening: finishDictation()
        case .transcribing: cancelDictation()
        }
    }

    func startDictation() {
        guard state.dictation == .idle else { return }
        guard state.live != .connecting && state.live != .closing else {
            alert("Wait for Live to connect or finish."); return
        }
        guard preflight(reserve: 1) else { return }
        let hadScreen = state.sharing || state.screenStarting
        guard state.startDictation() != nil else { return }
        hub.resolve(false)
        close(.review)
        windowQueryID = UUID()
        windowChoices = []
        close(.windows)
        applyGates()
        if hadScreen { pauseScreen() }
        runtime.microphone.flushPlayback()
        stopMic()
        resultTimer?.cancel()
        close(.result)
        transcript = ""
        showResult = false
        recording = Data()
        recordingSeconds = 0
        speakerLevel = 0
        insertionTarget = !runtime.offline && preferences.insert ? InsertionTarget.capture() : nil
        do {
            try startMic(voice: false)
            // Enforce a wall duration even when a device goes silent mid-recording.
            let epoch = state.dictationEpoch
            recordingTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled, let self, state.dictationEpoch == epoch,
                      state.dictation == .listening else { return }
                finishDictation()
            }
            log("Dictation started", "waveform")
        } catch {
            cancelDictation()
            alert("Couldn’t start the microphone. Check the selected input device.")
        }
    }

    func appendPCM(_ bytes: Data) {
        guard state.dictation == .listening else { return }
        let left = Wave.limit - recording.count
        recording.append(bytes.prefix(left))
        let duration = Double(recording.count) / Double(Wave.bytesPerSecond)
        if duration - recordingSeconds >= 0.07 {
            recordingSeconds = duration
            speakerLevel = LocalChecks.peak(bytes)
            let projected = UsageRecord.dictation(seconds: duration).service
            if projected + today.total >= budget(preferences.dailyLimit) ||
                projected + currentCost >= budget(preferences.sessionLimit) {
                cancelDictation()
                alert("Dictation stopped at the local budget limit. No audio was uploaded.")
                return
            }
        }
        if recording.count == Wave.limit { finishDictation() }
    }

    func finishDictation() {
        guard state.dictation == .listening else { return }
        heldEpoch = nil
        recordingTimer?.cancel()
        recordingTimer = nil
        // Include only samples already waiting for the main actor at release.
        let tail = runtime.microphone.finishInput()
        recording.append(tail.prefix(Wave.limit - recording.count))
        stopMic()
        let epoch = state.dictationEpoch
        let pcm = recording
        recording = Data()
        guard pcm.count >= 4_800 else {
            cancelDictation()
            alert(ServiceError.invalidAudio.localizedDescription)
            return
        }
        state.transcribe(epoch)
        let options = preferences
        let duration = Double(pcm.count) / Double(Wave.bytesPerSecond)
        dictationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let key = try await runtime.readKey()
                try Task.checkCancellation()
                guard state.dictationEpoch == epoch else { return }
                let charge = UsageRecord.dictation(seconds: duration)
                guard currentCost + charge.total <= budget(options.sessionLimit),
                      today.total + charge.total <= budget(options.dailyLimit) else {
                    cancelDictation()
                    alert("Not enough budget for this transcription.")
                    return
                }
                try ledger.save(charge)
                dictationCharge = charge
                let result = try await runtime.api.transcribeWithUsage(pcm: pcm, vocabulary: options.vocabulary, key: key)
                try Task.checkCancellation()
                guard state.dictationEpoch == epoch else { return }
                if let billed = result.billedSeconds {
                    dictationCharge?.service = UsageRecord.dictation(seconds: billed).service
                    dictationCharge?.estimated = false
                }
                var text = result.text
                if options.polish {
                    text = try await cleanIfAffordable(text, key: key, options: options, epoch: epoch)
                }
                guard state.dictationEpoch == epoch && !shouldStopForPrivacy else { return }
                let inserted = insertionTarget?.insert(text) == true
                log(inserted ? "Dictation inserted" : "Dictation ready to copy", "text.cursor")
                if inserted {
                    toast("Inserted", "checkmark.circle.fill")
                } else {
                    transcript = text
                    showResult = true
                    open(.result)
                    resultTimer = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(120))
                        if !Task.isCancelled { self?.dismissResult() }
                    }
                }
                endDictation(epoch, resume: true)
            } catch {
                guard !Task.isCancelled, state.dictationEpoch == epoch else { return }
                if error is LedgerError { storageFailed() }
                if let service = error as? ServiceError {
                    if service == .unauthorized { hasKey = false }
                    if service.explicitlyRejected, let reservation = dictationCharge {
                        voidReservation(reservation)
                        dictationCharge = nil
                    }
                }
                endDictation(epoch, resume: true)
                if case .invalidRequest(let problem) = error as? ServiceError {
                    showRejection(problem)
                } else {
                    alert(error.localizedDescription)
                }
            }
        }
    }

    private func cleanIfAffordable(_ text: String, key: String, options: Preferences, epoch: UInt64) async throws -> String {
        let quote = OpenAIClient.cleanupReserve(text)
        guard var charge = dictationCharge,
              currentCost + quote <= budget(options.sessionLimit),
              today.total + quote <= budget(options.dailyLimit) else {
            statusNote = "Skipped cleanup to stay within budget."
            return text
        }
        let initiallyEstimated = charge.estimated
        charge.backend = quote
        charge.estimated = true
        do { try ledger.save(charge) }
        catch {
            storageFailed()
            return text
        }
        dictationCharge = charge
        do {
            let cleaned = try await runtime.api.cleanWithUsage(text, key: key)
            try Task.checkCancellation()
            guard state.dictationEpoch == epoch else { throw CancellationError() }
            if let cost = cleaned.cost {
                dictationCharge?.backend = cost
                dictationCharge?.estimated = initiallyEstimated
            }
            if let result = cleaned.text { return result }
        } catch {
            try Task.checkCancellation()
            guard state.dictationEpoch == epoch else { throw CancellationError() }
            // An explicit cleanup rejection releases only the cleanup estimate.
            if let service = error as? ServiceError, service.explicitlyRejected {
                dictationCharge?.backend = 0
                dictationCharge?.estimated = initiallyEstimated
            }
        }
        statusNote = "Cleanup unavailable. Kept the original transcription."
        return text
    }

    func cancelDictation(resume: Bool = true) {
        guard state.dictation != .idle else { return }
        dictationTask?.cancel()
        stopMic()
        endDictation(state.dictationEpoch, resume: resume)
        log("Dictation cancelled", "xmark.circle")
    }

    private func endDictation(_ epoch: UInt64, resume: Bool) {
        guard state.dictationEpoch == epoch else { return }
        recordingTimer?.cancel()
        recordingTimer = nil
        let atLimit = budgetReached
        if let charge = dictationCharge { persist(charge) }
        dictationCharge = nil
        recording = Data()
        speakerLevel = 0
        heldEpoch = nil
        insertionTarget = nil
        dictationTask = nil
        state.clearDictation(epoch)
        if state.live.connected && resume {
            guard ledgerHealthy && !atLimit && !budgetReached && !shouldStopForPrivacy else { stopLive(); return }
            do {
                try startMic(voice: true)
                applyGates()
                quietUntil = runtime.now() + 1.2
                toast(state.muted ? "Live mic stays muted" : "Live audio resumed", "waveform")
            } catch {
                stopLive()
                alert("Couldn’t restart Live audio. Start a new session.")
            }
        }
    }

    func copyResult() {
        guard !transcript.isEmpty else { return }
        if !runtime.offline {
            let board = NSPasteboard.general
            board.clearContents()
            guard board.setString(transcript, forType: .string) else { alert("Clipboard unavailable."); return }
        }
        dismissResult()
        toast(runtime.offline ? "Offline preview" : "Copied", "doc.on.doc")
    }

    func dismissResult() {
        resultTimer?.cancel()
        transcript = ""
        showResult = false
        close(.result)
    }
}
