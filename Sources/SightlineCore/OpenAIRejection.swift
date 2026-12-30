import Foundation

/// Keep only identifiers from the public API schema. Error messages, arbitrary
/// fields and the request body can contain user content, credentials or SDP.
public struct OpenAIRejection: Equatable, Sendable {
    package enum Operation: Equatable, Sendable {
        case live(RouterModel), dictation, cleanup

        var path: String {
            switch self {
            case .live: return "live/sessions"
            case .dictation: return "audio/transcriptions"
            case .cleanup: return "responses"
            }
        }
    }

    enum Tuning: String, Sendable {
        case wake = "session.wake_policy.vad_threshold"
        case acknowledgement = "session.delegation.acknowledgement_delay_ms"
        case reasoning = "session.delegation.responses.reasoning.effort"
    }

    private let operation: Operation
    public let status: Int
    public let parameter: String?
    public let code: String?
    public let requestID: String?
    private let clientID: UUID
    private let mayCorrect: Bool

    private static let codes: Set<String> = [
        "unknown_parameter", "unsupported_parameter", "unsupported_value", "invalid_value",
        "invalid_parameter", "missing_required_parameter", "invalid_type", "invalid_request_error",
        "invalid_json_schema", "invalid_function_parameters", "invalid_json", "invalid_sdp", "invalid_offer",
        "model_not_found", "model_not_supported", "unsupported_model", "model_access_denied",
        "invalid_service_tier", "context_length_exceeded", "insufficient_quota", "billing_hard_limit_reached",
        "content_policy_violation", "safety_violation", "invalid_audio", "audio_too_short", "invalid_file_format"
    ]
    private static let fields: Set<String> = [
        "model", "file", "keywords", "input", "instructions", "store", "reasoning", "reasoning.effort",
        "max_output_tokens", "service_tier", "transport", "transport.type", "transport.sdp",
        "session", "session.model", "session.store", "session.instructions", "session.wake_policy",
        "session.wake_policy.type", "session.wake_policy.vad_threshold", "session.idle_timeout_s",
        "session.delegation", "session.delegation.type", "session.delegation.acknowledgement_delay_ms",
        "session.delegation.responses", "session.delegation.responses.model",
        "session.delegation.responses.reasoning", "session.delegation.responses.reasoning.effort",
        "session.delegation.responses.service_tier", "session.delegation.responses.max_output_tokens",
        "session.delegation.responses.instructions", "session.delegation.responses.tools",
        "session.delegation.responses.parallel_tool_calls", "session.delegation.responses.tool_choice"
    ]

    private static func knownField(_ name: String) -> String? {
        guard name.utf8.count <= 160 else { return nil }
        if fields.contains(name) { return name }
        if name.hasPrefix("delegation.") || name.hasPrefix("wake_policy.") || name == "idle_timeout_s" {
            let path = "session." + name
            if fields.contains(path) { return path }
        }
        if name.range(of: #"^(session\.delegation\.responses\.|delegation\.responses\.)?tools(\[[0-9]{1,3}\]|\.[0-9]{1,3})?(\.(parameters|name|strict|type|description))?$"#, options: .regularExpression) != nil {
            return "session.delegation.responses.tools"
        }
        if name.range(of: #"^keywords\[[0-9]{0,3}\]$"#, options: .regularExpression) != nil { return "keywords" }
        return nil
    }

    package init(operation: Operation, status: Int, payload: Data, requestID: String?,
                 clientID: UUID, mayCorrect: Bool) {
        self.operation = operation
        self.status = status
        self.clientID = clientID
        self.requestID = requestID.flatMap {
            $0.utf8.count == 36 && $0.range(of: #"^req_[a-fA-F0-9]{32}$"#, options: .regularExpression) != nil ? $0 : nil
        }
        let object = payload.count <= 64 * 1024 ? (try? JSONSerialization.jsonObject(with: payload)) as? JSONObject : nil
        let error = object?["error"] as? JSONObject
        let type = error?["type"] as? String
        self.mayCorrect = mayCorrect && (type == nil || type == "invalid_request_error")
        let rawCode = error?["code"] as? String
        code = rawCode.flatMap { Self.codes.contains($0) ? $0 : nil }
        if let field = error?["param"] as? String {
            parameter = Self.knownField(field)
        } else if let message = error?["message"] as? String,
                  code == "unknown_parameter" || code == "unsupported_parameter",
                  message.hasPrefix("Unknown parameter: '") || message.hasPrefix("Unsupported parameter: '") {
            // Some rejections name the field only inside a quoted template.
            // Retain just the canonical field, never any part of the message.
            let pieces = message.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
            parameter = pieces.count == 3 ? Self.knownField(String(pieces[1])) : nil
        } else {
            parameter = nil
        }
    }

    /// Only a definitive rejection of an optional tuning setting can cause one
    /// corrected Live offer. Never resubmit an unknown error, audio or a tool call.
    var correction: Tuning? {
        guard case .live = operation, mayCorrect, status == 400,
              code == "unsupported_parameter" || code == "unknown_parameter" || code == "unsupported_value",
              let parameter else { return nil }
        if parameter == "session.delegation.responses.reasoning" { return .reasoning }
        return Tuning(rawValue: parameter)
    }

    public var title: String {
        switch operation {
        case .live(let router): return "Live · \(router.displayName) · HTTP \(status)"
        case .dictation: return "Dictation · HTTP \(status)"
        case .cleanup: return "Cleanup · HTTP \(status)"
        }
    }

    public var rejectedTools: Bool {
        guard case .live = operation, code != "content_policy_violation", code != "safety_violation" else { return false }
        return parameter == "session.delegation.responses.tools" ||
            parameter == "session.delegation.responses.tool_choice" ||
            parameter == "session.delegation.responses.parallel_tool_calls" ||
            code == "invalid_json_schema" || code == "invalid_function_parameters"
    }

    public var guidance: String {
        switch code {
        case "content_policy_violation", "safety_violation": return "OpenAI blocked this request. It wasn’t retried."
        case "billing_hard_limit_reached", "insufficient_quota": return "Check your OpenAI project’s billing and limits."
        case "invalid_service_tier": return "Check Standard tier access for this OpenAI project."
        case "invalid_sdp", "invalid_offer": return "OpenAI rejected the WebRTC connection offer."
        case "audio_too_short": return "Record a longer phrase after Listening appears."
        default: break
        }
        switch operation {
        case .live(let router):
            if rejectedTools { return "OpenAI rejected the T3 tool configuration." }
            switch parameter {
            case "session.model": return "Check GPT-Live 1.2 access for this OpenAI project."
            case "session.delegation.responses.model":
                return "Check \(router.displayName) access or choose a different backend in Settings → Live."
            case "transport", "transport.type", "transport.sdp": return "OpenAI rejected the WebRTC connection offer."
            case "session.wake_policy", "session.wake_policy.type", "session.wake_policy.vad_threshold", "session.idle_timeout_s":
                return "OpenAI rejected speech wake or standby. Review Standby after in Settings → Live."
            case "session.delegation.responses.service_tier":
                return "OpenAI rejected the Standard tier for \(router.displayName)."
            case "session.delegation.responses.reasoning", "session.delegation.responses.reasoning.effort":
                return "OpenAI rejected the reasoning setting for \(router.displayName)."
            case "session.delegation.acknowledgement_delay_ms":
                return "OpenAI rejected the acknowledgement delay."
            default:
                if ["model_not_found", "unsupported_model", "model_not_supported", "model_access_denied"].contains(code ?? "") {
                    return "Check GPT-Live 1.2 and \(router.displayName) access for this project."
                }
                return "OpenAI rejected Live setup. Copy details for troubleshooting."
            }
        case .dictation:
            if parameter == "keywords" { return "Check custom vocabulary in Settings → Dictation." }
            if parameter == "model" { return "Check GPT-Transcribe access for this OpenAI project." }
            if parameter == "file" || code == "invalid_audio" || code == "invalid_file_format" {
                return "OpenAI couldn’t read the recording. Check the microphone and record a new phrase."
            }
            return "OpenAI rejected the transcription. Copy details for troubleshooting."
        case .cleanup: return "OpenAI rejected cleanup. The original transcript is available."
        }
    }

    public var details: String {
        var lines = ["POST /v1/" + operation.path, "HTTP \(status)"]
        if case .live(let router) = operation {
            lines.append("Voice model gpt-live-1.2")
            lines.append("Backend " + router.rawValue)
        }
        if let code { lines.append("Code " + code) }
        if let parameter { lines.append("Parameter " + parameter) }
        if let requestID { lines.append("Request " + requestID) }
        lines.append("Client request " + clientID.uuidString)
        return lines.joined(separator: "\n")
    }
}
