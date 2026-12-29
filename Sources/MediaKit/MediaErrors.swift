import Foundation

public enum AudioServiceError: Error, LocalizedError, Equatable, Sendable {
    case invalidHardwareFormat(sampleRate: Double, channels: UInt32)
    case voiceProcessingUnavailable(String)
    case converterUnavailable
    case engineStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidHardwareFormat(sampleRate, channels):
            return "Invalid audio hardware format (sampleRate: \(sampleRate), channels: \(channels))."
        case let .voiceProcessingUnavailable(detail):
            return "Voice processing is unavailable: \(detail)"
        case .converterUnavailable:
            return "Unable to create audio format converter for 24 kHz mono PCM16."
        case let .engineStartFailed(detail):
            return "Audio engine failed to start: \(detail)"
        }
    }
}

public enum WindowCaptureError: Error, LocalizedError, Equatable, Sendable {
    case permissionDenied
    case invalidFPS(Double)
    case windowNotFound(UInt32)
    case selfCaptureForbidden
    case windowNotShareable(String)
    case cancelled
    case streamStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is required to capture a window."
        case let .invalidFPS(fps):
            return "Invalid capture frame rate: \(fps)."
        case let .windowNotFound(id):
            return "Window \(id) is no longer available."
        case .selfCaptureForbidden:
            return "Sightline cannot capture its own windows."
        case let .windowNotShareable(reason):
            return "Window cannot be shared: \(reason)"
        case .cancelled:
            return "Window capture start was cancelled."
        case let .streamStartFailed(detail):
            return "Window capture stream failed to start: \(detail)"
        }
    }
}
