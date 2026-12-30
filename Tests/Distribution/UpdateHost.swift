import AppKit
import Foundation

/// A disposable application with the production update controller. Its bundle
/// ID, defaults, feed, signing key and install directory belong to one test.
@main @MainActor final class UpdateHost: NSObject, NSApplicationDelegate {
    private let updates = SoftwareUpdates()
    static func main() {
        let app = NSApplication.shared
        let host = UpdateHost()
        app.delegate = host
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(host) { app.run() }
    }

    private func report(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let id = Bundle.main.bundleIdentifier, id.hasPrefix("com.guxie.sightline.test."),
              let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              URL(string: feed)?.host == "127.0.0.1" else { exit(2) }
        let scenario = CommandLine.arguments[1]
        updates.start { true }
        report("automatic \(updates.checks) install \(updates.downloads)")
        Task {
            var previous = ""
            for tick in 0..<600 {
                let phase = String(describing: updates.phase)
                if previous != phase {
                    report(phase)
                    previous = phase
                }
                let finished: Bool
                switch updates.phase {
                case .idle: finished = scenario == "disabled" && tick > 20
                case .ready, .failed, .unavailable, .current, .inactive: finished = true
                case .available: finished = scenario == "notify" && updates.canCheck && tick > 20
                default: finished = false
                }
                if finished {
                    try? await Task.sleep(for: .milliseconds(200))
                    report("finish \(updates.phase) canCheck \(updates.canCheck)")
                    NSApp.terminate(nil)
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            report("timeout")
            exit(3)
        }
    }
}
