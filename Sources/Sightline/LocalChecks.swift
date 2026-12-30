import AppKit
import CoreImage
import CoreVideo
import MediaKit
import Observation
import SightlineCore
import SwiftUI

/// Local-only capture lease. It has no bridge, provider, Keychain, or ledger.
@MainActor @Observable
final class LocalChecks {
    enum Mode { case idle, microphone, loading, choosing, previewing, preview }
    private(set) var mode = Mode.idle
    private(set) var gesture = "Press a shortcut to check it."
    private(set) var level = 0.0
    private(set) var testingLive = false
    private(set) var windows = [CaptureWindow]()
    private(set) var snapshot: NSImage?
    private(set) var issue: String?
    @ObservationIgnored private let audio: any AudioDevice
    @ObservationIgnored private let screen: any ScreenDevice
    @ObservationIgnored private let list: () async throws -> [CaptureWindow]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var closed = false

    init(runtime: Runtime) {
        audio = runtime.microphone
        screen = runtime.screen
        list = runtime.windows
    }

    func recognize(_ action: GestureMachine.Action) {
        switch action {
        case .toggleLive: gesture = "Right Control detected"
        case .toggleDictation: gesture = "Right Command detected"
        case .beginHold: gesture = "Right Command held"
        case .endHold: gesture = "Right Command released"
        case .abandonHold: gesture = "Hold cancelled"
        }
    }

    func testMic(live: Bool = false) {
        guard !closed else { return }
        clear()
        let epoch = generation
        mode = .microphone
        testingLive = live
        audio.onPCM = { [weak self] data in
            guard let self, self.generation == epoch else { return }
            self.level = max(Self.peak(data), self.level * 0.65)
        }
        audio.onFailure = { [weak self] _ in
            guard let self, self.generation == epoch else { return }
            self.clear("The microphone became unavailable.")
        }
        do {
            try audio.start(voiceProcessing: live)
            if live { audio.play(Coordinator.readyCue) }
            expire(after: 10)
        } catch { clear("Check Microphone access and your selected input.") }
    }

    func loadWindows() {
        guard !closed else { return }
        clear()
        let epoch = generation
        mode = .loading
        task = Task { [weak self, list] in
            let items = try? await list()
            guard let self, self.generation == epoch else { return }
            guard let items, !items.isEmpty else {
                self.clear("No visible windows. Check Screen Recording access.")
                return
            }
            self.windows = items
            self.mode = .choosing
        }
        expire(after: 30)
    }

    func preview(_ window: CaptureWindow) {
        guard !closed, mode == .choosing, windows.contains(window) else { return }
        clear()
        let epoch = generation
        mode = .previewing
        screen.onFrame = { [weak self] bytes, width, height in
            guard let self, self.generation == epoch else { return }
            // Stop the source as soon as one frame arrives. Show only a local copy.
            self.clear()
            guard let image = Self.image(bytes, width: width, height: height) else {
                self.issue = "Couldn’t render the preview."
                return
            }
            self.snapshot = image
            self.mode = .preview
            self.expire(after: 15)
        }
        screen.onFailure = { [weak self] _ in
            guard let self, self.generation == epoch else { return }
            self.clear("The window is no longer available.")
        }
        task = Task { [weak self, screen] in
            guard !Task.isCancelled else { return }
            do { try await screen.start(window: window, fps: 1) }
            catch {
                guard self?.generation == epoch else { return }
                self?.clear("Check Screen Recording access and choose a visible window.")
            }
        }
        expire(after: 8)
    }

    func end() {
        clear()
        closed = true
    }

    func clear(_ error: String? = nil) {
        guard !closed else { return }
        generation &+= 1
        task?.cancel()
        task = nil
        timeout?.cancel()
        timeout = nil
        if mode == .microphone {
            audio.onPCM = nil
            audio.onFailure = nil
            audio.stop()
        }
        if mode == .previewing {
            screen.onFrame = nil
            screen.onFailure = nil
            screen.stop()
        }
        issue = error
        windows = []
        snapshot = nil
        mode = .idle
        level = 0
        testingLive = false
    }

    private func expire(after seconds: Int) {
        let epoch = generation
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled && self?.generation == epoch { self?.clear() }
        }
    }

    static func peak(_ bytes: Data) -> Double {
        let peak: Int = bytes.withUnsafeBytes { raw in
            stride(from: 0, to: max(0, raw.count - 1), by: 16).reduce(0) { value, offset in
                max(value, abs(Int(raw.loadUnaligned(fromByteOffset: offset, as: Int16.self))))
            }
        }
        return min(Double(peak) / 8_000, 1)
    }

    static func image(_ bytes: Data, width: Int, height: Int) -> NSImage? {
        guard (2...1280).contains(width), (2...720).contains(height),
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              bytes.count == width * height * 3 / 2 else { return nil }
        var pixel: CVPixelBuffer?
        let code = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                       nil, &pixel)
        guard code == kCVReturnSuccess, let pixel,
              CVPixelBufferLockBaseAddress(pixel, []) == kCVReturnSuccess else { return nil }
        let copied = bytes.withUnsafeBytes { source -> Bool in
            defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
            guard let begin = source.baseAddress else { return false }
            var offset = 0
            for plane in 0..<2 {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(pixel, plane) else { return false }
                let stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, plane)
                for row in 0..<(plane == 0 ? height : height / 2) {
                    memcpy(base.advanced(by: row * stride), begin.advanced(by: offset), width)
                    offset += width
                }
            }
            return true
        }
        guard copied else { return nil }
        let input = CIImage(cvPixelBuffer: pixel)
        guard let image = CIContext(options: [.cacheIntermediates: false]).createCGImage(input, from: input.extent)
            else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: width, height: height))
    }
}

struct ChecksPanel: View {
    var app: Coordinator
    let checks: LocalChecks
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Check your setup").font(.title2.bold())
                Spacer()
                if app.runtime.offline { OfflineBadge() }
                else { Label("Local only", systemImage: "lock.fill").foregroundStyle(Color.sea) }
            }
            Text("While this panel is open, shortcuts run a test. No API calls or charges.")
                .foregroundStyle(.secondary)
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Shortcuts").font(.headline)
                    Text(app.hotkeys.installed || app.runtime.offline ? checks.gesture : "Allow Input Monitoring in Settings.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                KeyCap(text: "Right ⌘")
                KeyCap(text: "Right ⌃")
            }.panel(padding: 12)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(checks.testingLive ? "Live audio" : "Microphone", systemImage: "mic").font(.headline)
                    Spacer()
                    if checks.mode == .microphone {
                        Button("Stop") { checks.clear() }
                    } else {
                        Button("Test mic") { checks.testMic() }.disabled(!app.permissions.microphone)
                        Button("Test Live audio") { checks.testMic(live: true) }.disabled(!app.permissions.microphone)
                    }
                }
                ProgressView(value: checks.level).progressViewStyle(.linear)
                    .accessibilityLabel("Input level")
                Text(checks.testingLive
                    ? "Listen for a tone, then speak. If either fails, check Sound → Input and Output."
                    : "Each test lasts 10 seconds. Live audio also plays the ready sound.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.panel(padding: 12)
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Label("Window preview", systemImage: "macwindow").font(.headline)
                    Spacer()
                    if [.loading, .choosing, .previewing, .preview].contains(checks.mode) {
                        Button(checks.mode == .preview ? "Clear" : "Cancel") { checks.clear() }
                    } else {
                        Button("Choose window…", action: checks.loadWindows).disabled(!app.permissions.screen)
                    }
                }
                switch checks.mode {
                case .loading, .previewing: ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                case .choosing:
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(checks.windows) { window in
                                Button("\(window.appName) · \(window.title)") { checks.preview(window) }
                                    .lineLimit(1).buttonStyle(.link)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .preview:
                    if let image = checks.snapshot {
                        Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity)
                            .accessibilityLabel("Local preview")
                    }
                    Text("Capture stopped. This image clears in 15 seconds.").font(.caption)
                default:
                    Text("See one frame from a window you choose. Allow Screen Recording first.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxHeight: .infinity, alignment: .top).panel(padding: 12)
            if let error = checks.issue { Text(error).font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Done", action: app.finishChecks).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 500, height: 520).tint(.sea)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}
