import Foundation

/// Errors thrown by `LiveBridge` operations.
public enum LiveBridgeError: Error, LocalizedError, Sendable, Equatable {
    case invalidState(String)
    case closed
    case launchFailed(String)
    case offerTimeout
    case invalidAnswer(String)
    case protocolViolation(String)
    case transportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidState(let detail):
            return detail
        case .closed:
            return "Transport bridge is closed"
        case .launchFailed(let detail):
            return detail
        case .offerTimeout:
            return "Timed out waiting for WebRTC offer"
        case .invalidAnswer(let detail):
            return detail
        case .protocolViolation(let detail):
            return detail
        case .transportFailed(let detail):
            return detail
        }
    }
}
