import AppKit
import Foundation
import MediaKit
import Observation
import SightlineCore

enum Destination { case dashboard, settings, windows, review, result, checks }
struct ActivityEntry: Identifiable {
    let id = UUID()
    let time = Date()
    let icon: String
    let text: String
}

@MainActor @Observable
final class Coordinator {
    let runtime: Runtime
    let ledger: Ledger
    let hub: ThreadHub
    let hotkeys = Hotkeys()
    let updates = SoftwareUpdates()
    var state = SessionState()
    var preferences: Preferences {
        didSet {
            hotkeys.gesture = preferences.gesture
            if !runtime.offline { preferences.persist() }
        }
    }
    var settingsSection = SettingsSection.setup
    var checks: LocalChecks?
    var permissions = Permissions()
    var hasKey = false
    var isSavingKey = false
    var ledgerHealthy = true
    var issue: String? {
        didSet { requestProblem = nil }
    }
    private(set) var requestProblem: OpenAIRejection?
    var statusNote: String?
    var activity: [ActivityEntry] = []
    var records: [UsageRecord] = []
    var meter: LiveMeter?
    var context: Double?
    var transcript = ""
    var captions = ""
    var window: CaptureWindow?
    var windowChoices: [CaptureWindow] = []
    var loadingWindows = false
    var speakerLevel = 0.0
    var livePhase = LiveSignal.Phase.startingMic
    var liveLevel = 0.0
    @ObservationIgnored var liveSignal = LiveSignal()
    @ObservationIgnored var readyCuePending = false
    @ObservationIgnored var liveMilestones = Set<String>()
    var recordingSeconds = 0.0
    var dictationCharge: UsageRecord?
    var hasShared = false
    var began = Date()
    var showResult = false

    @ObservationIgnored var open: (Destination) -> Void = { _ in }
    @ObservationIgnored var close: (Destination) -> Void = { _ in }
    @ObservationIgnored var toast: (String, String) -> Void = { _, _ in }
    @ObservationIgnored var bridge: (any VoiceBridge)?
    @ObservationIgnored var dictationTask: Task<Void, Never>?
    @ObservationIgnored var connectTask: Task<Void, Never>?
    @ObservationIgnored var closeTask: Task<Void, Never>?
    @ObservationIgnored var tickTask: Task<Void, Never>?
    @ObservationIgnored var startupTimer: Task<Void, Never>?
    @ObservationIgnored var shareTask: Task<Void, Never>?
    @ObservationIgnored var resultTimer: Task<Void, Never>?
    @ObservationIgnored var toolTask: Task<Void, Never>?
    @ObservationIgnored var pendingBatches: [Delegations.Batch] = []
    @ObservationIgnored var delegations = Delegations()
    @ObservationIgnored var announced = Set<String>()
    @ObservationIgnored var quietUntil = 0.0
    @ObservationIgnored var liveTools = Set<VoiceTool>()
    @ObservationIgnored var standbyOnStart = false
    @ObservationIgnored var awaitingFirstWake = false
    @ObservationIgnored var pendingContext: String?
    @ObservationIgnored var recordingTimer: Task<Void, Never>?
    @ObservationIgnored var insertionTarget: InsertionTarget?
    @ObservationIgnored var heldEpoch: UInt64?
    @ObservationIgnored var recording = Data()
    @ObservationIgnored var micActive = false
    @ObservationIgnored var inputGeneration: UInt64 = 0
    @ObservationIgnored var lastLedgerWrite = 0.0
    @ObservationIgnored var warned = false
    @ObservationIgnored var windowQueryID = UUID()
    enum PrivacyBlock { case sleep, display, session, lock }
    private var privacyBlocks = Set<PrivacyBlock>()
    var shouldStopForPrivacy: Bool { !privacyBlocks.isEmpty }

    init(runtime: Runtime, ledger: Ledger) {
        self.runtime = runtime
        self.ledger = ledger
        hub = ThreadHub(client: runtime.threads, ledger: ledger)
        preferences = runtime.offline ? Preferences() : Preferences.saved
        if runtime.offline {
            hasKey = true
            preferences.project = "p"
            permissions = .init(microphone: true, shortcuts: false, insertion: false, screen: true)
            updates.preview(.current) { [weak self] in self?.canRestartForUpdate == true }
        }
        hotkeys.gesture = preferences.gesture
        hotkeys.onAction = { [weak self] action in self?.handle(action) }
        hotkeys.onEscape = { [weak self] in
            guard let self else { return }
            if self.checks != nil { self.finishChecks() }
            else if self.hub.proposal != nil { self.hub.resolve(false); self.close(.review) }
            else if self.state.dictation == .listening { self.cancelDictation() }
            else if self.state.live == .connecting { self.stopLive() }
        }
        hotkeys.onDisabled = { [weak self] in
            guard let self else { return }
            self.shortcutsUnavailable()
        }
        hub.onReview = { [weak self] in self?.open(.review) }
        hub.onUpdate = { [weak self] in
            self?.log("T3 thread updated", "bubble.left.and.bubble.right")
            self?.deliverUpdates()
        }
        do { records = try ledger.usage() }
        catch { storageFailed() }
    }

    func prepare() async {
        if runtime.offline {
            await hub.discover()
            await hub.connect(interactive: true, project: preferences.project)
            return
        }
        checkPermissions()
        hasKey = await Task.detached { KeyVault.exists() }.value
        if !hasKey { open(.settings) }
        if preferences.reconnect {
            await hub.discover()
            if hub.endpoint != nil { await hub.connect(interactive: false, project: preferences.project) }
        }
    }

    var status: String {
        if checks != nil { return "Local test" }
        if state.dictation == .listening { return "Listening" }
        if state.dictation == .transcribing { return "Transcribing" }
        if state.live.connected && state.muted { return "Mic muted" }
        if requestProblem != nil && !state.isBusy { return "Needs attention" }
        return state.live.title
    }

    var today: UsageTotals {
        let start = Calendar.current.startOfDay(for: Date())
        return UsageTotals(currentRecords.filter { $0.date >= start })
    }
    var month: UsageTotals {
        let start = Calendar.current.dateInterval(of: .month, for: Date())?.start ?? .distantPast
        return UsageTotals(currentRecords.filter { $0.date >= start })
    }
    var currentRecords: [UsageRecord] {
        var result = records
        if let active = meter?.record, !result.contains(where: { $0.id == active.id }) { result.insert(active, at: 0) }
        if let item = dictationCharge, !result.contains(where: { $0.id == item.id }) { result.insert(item, at: 0) }
        return result
    }
    var currentCost: Int64 { (meter?.record.total ?? 0) + (dictationCharge?.total ?? 0) }
    var keyReady: Bool { hasKey && ledgerHealthy }
    var canRestartForUpdate: Bool {
        !state.isBusy && checks == nil && !isSavingKey && !showResult && !shouldStopForPrivacy
            && !hub.busy && hub.proposal == nil && !hub.operations.contains { $0.stage == .sending }
    }
    var budgetReached: Bool {
        currentCost >= budget(preferences.sessionLimit) || today.total >= budget(preferences.dailyLimit)
    }
    var liveLabel: String {
        switch state.live {
        case .off: return "Start Live"
        case .connecting: return "Cancel"
        case .closing: return "Finishing…"
        case .live, .standby: return "Stop Live"
        }
    }

    func budget(_ amount: Double) -> Int64 { Int64((min(10_000, max(0.01, amount)) * 1_000_000).rounded()) }

    func preflight(reserve: Int64) -> Bool {
        guard !updates.restarting else { return false }
        if checks != nil { open(.checks); return false }
        guard ledgerHealthy else { storageFailed(); return false }
        guard !isSavingKey else { alert("Wait for Keychain to finish."); return false }
        guard hasKey && permissions.microphone else {
            alert(hasKey ? "Allow microphone access to start." : "Add your OpenAI key to start.")
            openSettings()
            return false
        }
        guard runtime.offline || !InsertionTarget.secureInput else {
            alert("Secure input is active. Leave the password field first.")
            return false
        }
        guard !shouldStopForPrivacy else { alert("Unlock the Mac before starting."); return false }
        guard today.total + reserve <= budget(preferences.dailyLimit),
              currentCost + reserve <= budget(preferences.sessionLimit) else {
            alert("Usage limit reached. Check the budget in Settings.")
            return false
        }
        issue = nil
        statusNote = nil
        return true
    }

    func checkPermissions() {
        guard !runtime.offline else { return }
        permissions = .current()
        if permissions.shortcuts { hotkeys.install() }
        else if hotkeys.installed { shortcutsUnavailable() }
        if !permissions.microphone && checks?.mode == .microphone { checks?.clear() }
        if !permissions.screen && (checks?.mode == .previewing || checks?.mode == .preview) { checks?.clear() }
        if !permissions.microphone && state.isBusy { stopEverything() }
        if !permissions.screen && (state.sharing || state.screenStarting) { pauseScreen() }
    }

    func shortcutsUnavailable() {
        hotkeys.uninstall()
        if state.dictation == .listening { cancelDictation() }
        issue = "Shortcuts were interrupted. Use the menu bar or check Input Monitoring."
    }

    func beginChecks() {
        guard !state.isBusy, !shouldStopForPrivacy, !updates.restarting else { return }
        checkPermissions()
        windowQueryID = UUID()
        windowChoices = []
        close(.windows)
        if checks == nil { checks = LocalChecks(runtime: runtime) }
        open(.checks)
    }

    func finishChecks() {
        guard let checks else { return }
        checks.end()
        self.checks = nil
        hotkeys.reset()
        close(.checks)
    }

    func openSettings(_ section: SettingsSection = .setup) {
        settingsSection = section
        open(.settings)
    }

    func requestPermission(_ pane: Permissions.Pane) {
        guard !runtime.offline else { return }
        Task {
            await pane.request()
            checkPermissions()
        }
    }

    func saveKey(_ value: String?) {
        guard !runtime.offline && !isSavingKey && !state.isBusy && !updates.restarting else { return }
        isSavingKey = true
        Task {
            defer { isSavingKey = false }
            do {
                try await Task.detached {
                    if let value { try KeyVault.save(value) } else { try KeyVault.forget() }
                }.value
                hasKey = value != nil
                statusNote = hasKey ? "Key saved in Keychain" : "Key removed"
                issue = nil
            } catch { issue = error.localizedDescription }
        }
    }

    func handle(_ action: GestureMachine.Action) {
        if let checks { checks.recognize(action); return }
        switch action {
        case .toggleLive: toggleLive()
        case .toggleDictation: toggleDictation()
        case .beginHold:
            if state.dictation == .idle { startDictation() }
            // A second, slower press must finish a tap-started recording on release.
            if state.dictation == .listening { heldEpoch = state.dictationEpoch }
        case .endHold:
            if heldEpoch == state.dictationEpoch { finishDictation() }
            heldEpoch = nil
        case .abandonHold:
            if heldEpoch == state.dictationEpoch { cancelDictation() }
            heldEpoch = nil
        }
    }

    func startMic(voice: Bool) throws {
        stopMic()
        if voice { resetLiveInput() }
        let generation = inputGeneration
        runtime.microphone.onPCM = { [weak self] pcm in
            guard let self, self.inputGeneration == generation, self.micActive else { return }
            if self.state.dictation == .listening { self.appendPCM(pcm) }
            else if self.state.allowsLiveInput, pcm.count >= 2 {
                self.bridge?.send(audio: pcm)
                self.noteLiveInput(pcm)
            }
        }
        runtime.microphone.onFailure = { [weak self] _ in
            guard let self, self.inputGeneration == generation else { return }
            self.stopEverything()
            self.alert("Audio device changed or became unavailable. Check the input and try again.")
        }
        try runtime.microphone.start(voiceProcessing: voice)
        if voice && state.muted { runtime.microphone.setInputMuted(true) }
        micActive = true
    }

    func stopMic() {
        inputGeneration &+= 1
        runtime.microphone.onPCM = nil
        runtime.microphone.onFailure = nil
        if micActive { runtime.microphone.stop() }
        micActive = false
    }

    func stopEverything() {
        finishChecks()
        if state.live != .off { stopLive() }
        if state.dictation != .idle { cancelDictation(resume: false) }
        stopMic()
        hotkeys.reset()
        transcript = ""
        captions = ""
        showResult = false
        window = nil
        windowQueryID = UUID()
        windowChoices.removeAll()
        close(.result)
        close(.windows)
        close(.review)
        hub.resolve(false)
    }

    func shutDown() {
        stopEverything()
        if state.live == .closing { finalize(state.liveEpoch) }
        hotkeys.uninstall()
    }

    func log(_ title: String, _ icon: String) {
        activity.insert(ActivityEntry(icon: icon, text: title), at: 0)
        if activity.count > 60 { activity.removeLast() }
    }

    func alert(_ text: String) {
        issue = text
        toast(text, "exclamationmark.triangle.fill")
    }

    func showRejection(_ problem: OpenAIRejection) {
        issue = "\(problem.title)\n\(problem.guidance)"
        requestProblem = problem
        log(problem.title, "exclamationmark.triangle")
        toast(problem.title + " · See the menu for details", "exclamationmark.triangle.fill")
    }

    func copyRequestDetails() {
        guard let problem = requestProblem else { return }
        guard !runtime.offline else { toast("Simulated copy", "doc.on.doc"); return }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
        let text = "Sightline \(version)\n" + problem.details
        let board = NSPasteboard.general
        board.clearContents()
        toast(board.setString(text, forType: .string) ? "Request details copied" : "Clipboard unavailable", "doc.on.doc")
    }

    func storageFailed() {
        ledgerHealthy = false
        alert("Usage ledger unavailable. Capture stopped.")
    }

    func voidReservation(_ item: UsageRecord) {
        do { try ledger.voidReservation(item) } catch { storageFailed() }
    }

    func persist(_ item: UsageRecord) {
        do {
            try ledger.save(item)
            records.removeAll { $0.id == item.id }
            records.insert(item, at: 0)
        } catch { storageFailed() }
    }

    func resetForSleep(_ reason: PrivacyBlock = .sleep) {
        privacyBlocks.insert(reason)
        stopEverything()
        if state.live == .closing { finalize(state.liveEpoch) }
    }

    func wake(_ reason: PrivacyBlock = .sleep) {
        // The display frequently wakes before the login session is unlocked.
        privacyBlocks.remove(reason)
        guard privacyBlocks.isEmpty else { return }
        hotkeys.reset()
        checkPermissions()
    }
}
