import Foundation
import Observation
import Sparkle

/// Sparkle owns the schedule, persisted preferences, verified download, and install.
/// This class keeps UI state only. No session data or credentials enter the updater.
@MainActor @Observable
final class SoftwareUpdates: NSObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    enum Phase: Equatable {
        case inactive, idle, checking, current, available(String), downloading(String)
        case ready(String), failed, unavailable

        var version: String? {
            switch self {
            case let .available(value), let .downloading(value), let .ready(value): return value
            default: return nil
            }
        }

        var title: String {
            switch self {
            case .inactive: return "Updates are off in this build"
            case .idle: return "Ready to check"
            case .checking: return "Checking for updates…"
            case .current: return "Sightline is up to date"
            case .available(let version): return "Sightline \(version) is available"
            case .downloading(let version): return "Downloading \(version)…"
            case .ready(let version): return "\(version) will install when you quit"
            case .failed: return "Couldn’t check or complete this update"
            case .unavailable: return "Install Sightline in Applications to update"
            }
        }
    }

    private(set) var phase = Phase.inactive
    private(set) var checks = false
    private(set) var downloads = false
    private(set) var canCheck = false
    private(set) var restarting = false
    private(set) var lastCheck: Date?
    @ObservationIgnored private var updater: SPUUpdater?
    @ObservationIgnored private var observations = [NSKeyValueObservation]()
    @ObservationIgnored private var canRestart: () -> Bool = { false }
    @ObservationIgnored var willShowUpdate: () -> Void = {}
    @ObservationIgnored private var simulation = false

    var enabled: Bool { phase != .inactive && phase != .unavailable }
    var permitsRelaunch: Bool { !restarting && canRestart() }
    var hasUpdate: Bool { phase.version != nil }
    var menuTitle: String {
        switch phase {
        case .available(let v): return "View update to \(v)…"
        case .ready(let v): return "Install \(v) & Relaunch…"
        case .downloading, .checking: return phase.title
        default: return "Check for Updates…"
        }
    }

    func start(bundle: Bundle = .main, canRestart: @escaping () -> Bool) {
        guard updater == nil, !simulation, bundle.object(forInfoDictionaryKey: "SightlineRelease") as? Bool == true
            else { return }
        guard (try? bundle.bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == false,
              !bundle.bundlePath.contains("/AppTranslocation/") else {
            phase = .unavailable
            return
        }
        self.canRestart = canRestart
        let driver = SPUStandardUserDriver(hostBundle: bundle, delegate: self)
        let engine = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: self)
        do { try engine.start() } catch {
            phase = .unavailable
            return
        }
        updater = engine
        phase = .idle
        sync()
        // Sparkle can also change these settings through its own update window.
        for path in [\SPUUpdater.canCheckForUpdates, \.automaticallyChecksForUpdates, \.automaticallyDownloadsUpdates] {
            observations.append(engine.observe(path) { [weak self] _, _ in
                DispatchQueue.main.async { self?.sync() }
            })
        }
        if checks { engine.checkForUpdatesInBackground() }
    }

    private func sync() {
        guard let updater else { return }
        checks = updater.automaticallyChecksForUpdates
        downloads = updater.automaticallyDownloadsUpdates
        canCheck = updater.canCheckForUpdates
        lastCheck = updater.lastUpdateCheckDate
    }

    func setChecks(_ enabled: Bool) {
        guard self.enabled else { return }
        if simulation { checks = enabled; return }
        updater?.automaticallyChecksForUpdates = enabled
        sync()
    }

    func setDownloads(_ enabled: Bool) {
        guard checks, self.enabled else { return }
        if simulation { downloads = enabled; return }
        updater?.automaticallyDownloadsUpdates = enabled
        sync()
    }

    func check() {
        guard canCheck, permitsRelaunch else { return }
        if simulation {
            phase = .current
            lastCheck = Date()
            return
        }
        guard let updater, updater.canCheckForUpdates else { return }
        willShowUpdate()
        updater.checkForUpdates()
        sync()
    }

    // The demo exercises the same controls without starting Sparkle or touching defaults.
    func preview(_ phase: Phase, canRestart: @escaping () -> Bool) {
        guard updater == nil else { return }
        simulation = true
        self.canRestart = canRestart
        self.phase = phase
        checks = true
        downloads = true
        canCheck = true
        lastCheck = Date()
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        if !hasUpdate { phase = .checking }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        phase = .available(item.displayVersionString)
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        phase = .current
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        phase = .downloading(item.displayVersionString)
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        phase = .ready(item.displayVersionString)
        // Leave the install on normal quit and future checks under Sparkle's control.
        return false
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .skip { phase = .idle }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        if let error {
            restarting = false
            let failure = error as NSError
            switch (failure.domain, failure.code) {
            case (SUSparkleErrorDomain, Int(SUError.noUpdateError.rawValue)): phase = .current
            case (SUSparkleErrorDomain, Int(SUError.installationCanceledError.rawValue)): phase = .idle
            default: phase = .failed
            }
        } else if phase == .checking { phase = .idle }
        sync()
    }

    // A user may have started recording after opening Sparkle's install window.
    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool { permitsRelaunch }
    func updaterWillRelaunchApplication(_ updater: SPUUpdater) { restarting = true }

    // Scheduled notifications stay in the menu bar. A user-initiated check always
    // presents Sparkle's standard UI, including an already downloaded update.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                             andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                  state: SPUUserUpdateState) {
        if state.stage == .installing { phase = .ready(update.displayVersionString) }
        else { phase = .available(update.displayVersionString) }
    }
}
