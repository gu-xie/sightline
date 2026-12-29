import Foundation
import LiveTransport
import MediaKit
import SightlineCore
import T3Kit

@MainActor protocol AudioDevice: AnyObject {
    var onPCM: ((Data) -> Void)? { get set }
    var onFailure: ((String) -> Void)? { get set }
    func start(voiceProcessing: Bool) throws
    func setInputMuted(_ muted: Bool)
    func finishInput() -> Data
    func play(_ pcm: Data)
    func flushPlayback()
    func stop()
}
extension AudioService: AudioDevice {}

@MainActor protocol ScreenDevice: AnyObject {
    var onFrame: ((Data, Int, Int) -> Void)? { get set }
    var onFailure: ((String) -> Void)? { get set }
    func start(window: CaptureWindow, fps: Double) async throws
    func stop()
}
extension WindowCapture: ScreenDevice {}

@MainActor protocol VoiceBridge: AnyObject {
    var onEvent: ((Data) -> Void)? { get set }
    var onAudio: ((Data) -> Void)? { get set }
    var onFailure: ((String) -> Void)? { get set }
    func offer() async throws -> String
    func accept(answer: String) throws
    func send(event: Data)
    func send(audio: Data)
    func send(nv12: Data, width: Int, height: Int)
    func setMedia(mic: Bool, video: Bool, playback: Bool)
    func close()
}
extension LiveBridge: VoiceBridge {}

protocol Inference {
    func connect(offer: String, configuration: LiveConfiguration, key: String) async throws -> String
    func transcribeWithUsage(pcm: Data, vocabulary: String, key: String) async throws -> (text: String, billedSeconds: Double?)
    func cleanWithUsage(_ text: String, key: String) async throws -> (text: String?, cost: Int64?)
}
extension OpenAIClient: Inference {}

@MainActor
struct Runtime {
    let offline: Bool
    let microphone: any AudioDevice
    let screen: any ScreenDevice
    let api: any Inference
    let threads: any ThreadClient
    var windows: () async throws -> [CaptureWindow]
    var makeBridge: () -> any VoiceBridge
    var readKey: () async throws -> String
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var closeGrace: Duration = .seconds(15)

    static var transport: (python: URL, script: URL) {
        let bundle = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        #if DEBUG
        if Bundle.main.bundleURL.pathExtension != "app" {
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Transport")
            return (root.appendingPathComponent(".venv/bin/python"), root.appendingPathComponent("bridge.py"))
        }
        #endif
        return (bundle.appendingPathComponent("Python/bin/python3.12"),
                bundle.appendingPathComponent("Transport/bridge.py"))
    }

    static func native() -> Runtime {
        Runtime(offline: false, microphone: AudioService(), screen: WindowCapture(), api: OpenAIClient(),
                threads: T3Client(), windows: { try await WindowCapture.windows() }, makeBridge: {
                    let paths = Self.transport
                    return LiveBridge(python: paths.python, script: paths.script)
                }, readKey: { try await Task.detached { try KeyVault.read() }.value })
    }
}
