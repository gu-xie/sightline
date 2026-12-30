import Foundation
import MediaKit
import SightlineCore

/// A preview mode for trying the actual app without granting system permissions,
/// starting provider sessions or using any persistent credentials or history.
extension Runtime {
    static func demo() -> Runtime {
        Runtime(offline: true, microphone: SampleMicrophone(), screen: SampleWindow(),
                api: SampleProvider(), threads: SampleThreads(), windows: {
            [CaptureWindow(id: 101, appName: "Sketchbook", title: "Trail map"),
             CaptureWindow(id: 102, appName: "T3 Code", title: "Field notes")]
        }, makeBridge: { SampleBridge() }, readKey: { "offline" }, closeGrace: .milliseconds(400))
    }
}

@MainActor final class SampleMicrophone: AudioDevice {
    var onPCM: ((Data) -> Void)?
    var onFailure: ((String) -> Void)?
    private(set) var running = false
    private(set) var inputMuted = false
    private(set) var voiceMode = false
    private(set) var cuesPlayed = 0
    var tail = Data()
    private var producer: Task<Void, Never>?
    func start(voiceProcessing: Bool) throws {
        stop()
        running = true
        voiceMode = voiceProcessing
        producer = Task { [weak self] in
            while !Task.isCancelled {
                if self?.inputMuted == false { self?.onPCM?(Data(repeating: 9, count: 2_400)) }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
    func setInputMuted(_ muted: Bool) { inputMuted = muted }
    func finishInput() -> Data {
        defer { tail = Data() }
        return tail
    }
    func play(_ pcm: Data) {
        if running && voiceMode && pcm == Coordinator.readyCue { cuesPlayed += 1 }
    }
    func flushPlayback() {}
    func stop() { producer?.cancel(); producer = nil; running = false; inputMuted = false; tail = Data() }
}

@MainActor final class SampleWindow: ScreenDevice {
    var onFrame: ((Data, Int, Int) -> Void)?
    var onFailure: ((String) -> Void)?
    private(set) var running = false
    func start(window: CaptureWindow, fps: Double) async throws {
        running = true
        onFrame?(Data(count: 6), 2, 2)
    }
    func stop() { running = false }
}

struct SampleProvider: Inference {
    func connect(offer: String, configuration: LiveConfiguration, key: String) async throws -> String {
        try await Task.sleep(for: .milliseconds(180))
        return "offline"
    }
    func transcribeWithUsage(pcm: Data, vocabulary: String, key: String) async throws -> (text: String, billedSeconds: Double?) {
        _ = try Wave.encode(pcm)
        try await Task.sleep(for: .milliseconds(350))
        return ("Take the creek trail before the afternoon rain.", nil)
    }
    func cleanWithUsage(_ text: String, key: String) async throws -> (text: String?, cost: Int64?) { (text, 20) }
}

@MainActor final class SampleBridge: VoiceBridge {
    var onEvent: ((Data) -> Void)?
    var onAudio: ((Data) -> Void)?
    var onFailure: ((String) -> Void)?
    var shouldClose = true
    var autoWake = true
    var events: [JSONObject] = []
    private(set) var open = true
    private(set) var gates = (mic: false, video: false, playback: false)
    private(set) var audioBytes = 0
    private(set) var frames = 0
    func offer() async throws -> String { "offer" }
    func accept(answer: String) throws {
        emit(["type":"session.started"])
        guard autoWake else { return }
        emit(["type":"session.resumed"])
        emit(["type":"session.output_transcript.delta","delta":"I’m ready. What would you like to explore?"])
        onAudio?(Data(repeating: 9, count: 960))
    }
    func emit(_ event: JSONObject) {
        if let data = try? JSONSerialization.data(withJSONObject: event) { onEvent?(data) }
    }
    func exampleTool() {
        let id = UUID().uuidString
        func response(_ event: JSONObject) {
            emit(["type":"response.event", "delegation_id":id, "event":event])
        }
        response(["type":"response.created", "response":["id":id]])
        response(["type":"response.output_item.done", "item":[
            "type":"function_call", "name":"start_thread", "call_id":id,
            "arguments":#"{"title":"Check the trail map","message":"Review the elevation labels and flag any missing units."}"#
        ]])
        response(["type":"response.completed", "response":[
            "id":id,"status":"completed","usage":["input_tokens":164,"output_tokens":54]
        ] as JSONObject])
    }
    func send(event: Data) {
        guard let raw = try? JSONSerialization.jsonObject(with: event) as? JSONObject else { return }
        events.append(raw)
        if raw["type"] as? String == "session.close" && shouldClose {
            Task { [weak self] in self?.emit(["type":"session.closed"]) }
        }
    }
    func send(audio: Data) { audioBytes += audio.count }
    func send(nv12: Data, width: Int, height: Int) { frames += 1 }
    func setMedia(mic: Bool, video: Bool, playback: Bool) { gates = (mic,video,playback) }
    func close() { open = false }
}

@MainActor final class SampleThreads: ThreadClient {
    var connectedEndpointKey: String? = "local-test"
    var lastErrorDescription: String?
    var connectedLabel: String? { "Local simulation" }
    var grantedScope: String? { "Offline" }
    var rows: [JSONObject] = [
        ["id":"map", "projectId":"p", "runtimeMode":"approval-required", "status":"completed", "title":"Map legend and labels", "latestRunId":"r1"],
        ["id":"contrast", "projectId":"p", "runtimeMode":"approval-required", "status":"waiting", "title":"Contrast in dark mode", "latestRunId":"r2"]
    ]
    var calls: [(String, JSONObject)] = []
    var hook: ((String, JSONObject) async throws -> JSONObject?)?
    func discover() async throws -> String { "Local simulation" }
    func connect(interactive: Bool) async throws -> [String] {
        ["t3_project_list","t3_thread_wait"] + VoiceTool.allCases.map(\.mcpName)
    }
    func call(_ name: String, arguments: JSONObject) async throws -> JSONObject {
        calls.append((name, arguments))
        if let response = try await hook?(name, arguments) { return response }
        switch name {
        case "t3_project_list": return ["projects":[["id":"p","title":"Field notes"]]]
        case "t3_thread_list": return ["threads":rows]
        case "t3_thread_launch":
            let id = UUID().uuidString
            rows.insert(["id":id, "projectId":"p", "runtimeMode":"approval-required", "status":"running", "title":arguments["title"] ?? "",
                         "latestRunId":"run"], at: 0)
            return ["threadId":id,"runId":"run","status":"running"]
        case "t3_thread_wait":
            try await Task.sleep(for: .milliseconds(1100))
            if let index = rows.firstIndex(where: { $0["id"] as? String == arguments["threadId"] as? String }) {
                rows[index]["status"] = "completed"
            }
            return ["runId": arguments["runId"] ?? "", "status":"completed"]
        case "t3_thread_read":
            return ["items":[["type":"assistant_message","text":"Every elevation has a unit."]]]
        default: return [:]
        }
    }
    func disconnect() {}
}
