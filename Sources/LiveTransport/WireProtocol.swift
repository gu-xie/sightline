import Foundation

enum WireFrameKind: UInt8, Sendable {
    // Swift -> Python
    case offer = 0x01
    case answer = 0x02
    case mediaGate = 0x03
    case event = 0x04
    case audio = 0x05
    case videoNV12 = 0x06
    case ping = 0x07
    case shutdown = 0x08

    // Python -> Swift
    case offerSDP = 0x81
    case remoteEvent = 0x82
    case remoteAudio = 0x83
    case failure = 0x84
    case pong = 0x85
    case state = 0x86

    var isInboundFromBridge: Bool {
        switch self {
        case .offerSDP, .remoteEvent, .remoteAudio, .failure, .pong, .state:
            return true
        case .offer, .answer, .mediaGate, .event, .audio, .videoNV12, .ping, .shutdown:
            return false
        }
    }

    var maxPayloadBytes: Int {
        switch self {
        case .audio, .remoteAudio:
            return WireProtocol.maxAudioBytes
        case .videoNV12:
            return WireProtocol.maxVideoBytes
        case .offer, .answer, .mediaGate, .event, .ping, .shutdown,
             .offerSDP, .remoteEvent, .failure, .pong, .state:
            return WireProtocol.maxControlBytes
        }
    }
}

struct WireFrame: Sendable, Equatable {
    let kind: WireFrameKind
    let payload: Data
}

enum WireProtocol {
    static let version: UInt8 = 1
    static let headerSize = 8
    static let maxControlBytes = 256 * 1024
    static let maxAudioBytes = 192 * 1024
    static let maxVideoBytes = 4 * 1024 * 1024
    static let maxVideoWidth = 3840
    static let maxVideoHeight = 2160
    static let audioSampleRate = 24_000
    static let audioBytesPerSample = 2
    static let maxAudioBacklogBytes = 38_400 // up to two 400 ms Core Audio callbacks

    static func encode(kind: WireFrameKind, payload: Data = Data()) throws -> Data {
        let limit = kind.maxPayloadBytes
        guard payload.count <= limit else {
            throw LiveBridgeError.protocolViolation(
                "Outbound frame exceeds size limit (\(payload.count) > \(limit))"
            )
        }
        var data = Data(capacity: headerSize + payload.count)
        data.append(version)
        data.append(kind.rawValue)
        data.append(0)
        data.append(0)
        var lengthBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    static func encodeMediaGate(
        mic: Bool,
        video: Bool,
        playback: Bool,
        generation: UInt32
    ) -> Data {
        var payload = Data(capacity: 7)
        payload.append(mic ? 1 : 0)
        payload.append(video ? 1 : 0)
        payload.append(playback ? 1 : 0)
        var genBE = generation.bigEndian
        withUnsafeBytes(of: &genBE) { payload.append(contentsOf: $0) }
        // 7-byte control payload is always within bounds.
        return try! encode(kind: .mediaGate, payload: payload)
    }

    static func encodePing(sequence: UInt32) -> Data {
        var seqBE = sequence.bigEndian
        let payload = withUnsafeBytes(of: &seqBE) { Data($0) }
        return try! encode(kind: .ping, payload: payload)
    }

    static func encodeVideoNV12(
        width: Int,
        height: Int,
        generation: UInt32,
        nv12: Data
    ) -> Data? {
        guard width >= 2, height >= 2,
              width % 2 == 0, height % 2 == 0,
              width <= maxVideoWidth, height <= maxVideoHeight else {
            return nil
        }
        let expected = (width * height * 3) / 2
        guard nv12.count == expected else { return nil }
        let totalPayload = 12 + nv12.count
        guard totalPayload <= maxVideoBytes else { return nil }

        var frame = Data(capacity: headerSize + totalPayload)
        frame.append(version)
        frame.append(WireFrameKind.videoNV12.rawValue)
        frame.append(0)
        frame.append(0)
        var lengthBE = UInt32(totalPayload).bigEndian
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        var widthBE = UInt32(width).bigEndian
        var heightBE = UInt32(height).bigEndian
        var genBE = generation.bigEndian
        withUnsafeBytes(of: &widthBE) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: &heightBE) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: &genBE) { frame.append(contentsOf: $0) }
        frame.append(nv12)
        return frame
    }
}

/// Incremental framing parser with strict version, kind, and payload-size enforcement.
struct WireFrameDecoder {
    private var buffer = Data()
    private var readOffset = 0

    mutating func append(_ chunk: Data) throws -> [WireFrame] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var frames: [WireFrame] = []

        while true {
            let available = buffer.count - readOffset
            if available < WireProtocol.headerSize {
                break
            }

            let h0 = buffer[readOffset]
            let h1 = buffer[readOffset + 1]
            let length: Int =
                (Int(buffer[readOffset + 4]) << 24) |
                (Int(buffer[readOffset + 5]) << 16) |
                (Int(buffer[readOffset + 6]) << 8) |
                Int(buffer[readOffset + 7])

            guard h0 == WireProtocol.version else {
                throw LiveBridgeError.protocolViolation("Unsupported protocol version: \(h0)")
            }
            guard let kind = WireFrameKind(rawValue: h1), kind.isInboundFromBridge else {
                throw LiveBridgeError.protocolViolation(
                    String(format: "Unsupported frame kind: 0x%02x", h1)
                )
            }
            let limit = kind.maxPayloadBytes
            guard length <= limit else {
                throw LiveBridgeError.protocolViolation(
                    "Inbound frame exceeds size limit (\(length) > \(limit))"
                )
            }

            let frameBytes = WireProtocol.headerSize + length
            if available < frameBytes {
                break
            }

            let payloadStart = readOffset + WireProtocol.headerSize
            let payloadEnd = payloadStart + length
            let payload = length > 0 ? Data(buffer[payloadStart..<payloadEnd]) : Data()
            frames.append(WireFrame(kind: kind, payload: payload))
            readOffset = payloadEnd
        }

        compactIfNeeded()
        return frames
    }

    private mutating func compactIfNeeded() {
        if readOffset == buffer.count {
            buffer.removeAll(keepingCapacity: buffer.count <= 65_536)
            readOffset = 0
        } else if readOffset >= 65_536 && readOffset * 2 >= buffer.count {
            buffer = Data(buffer[readOffset...])
            readOffset = 0
        }
    }
}

enum ErrorSanitizer {
    private static let patterns: [NSRegularExpression] = {
        let raw = [
            "(?i)bearer\\s+[A-Za-z0-9._~+/=-]{6,}",
            "\\bsk-[A-Za-z0-9_-]{8,}\\b",
            "(?i)(api[_-]?key|token|secret|authorization)\\s*[:=]\\s*\\S+",
        ]
        return raw.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    static func sanitize(_ message: String, limit: Int = 240) -> String {
        var text = message
        for regex in patterns {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(
                in: text,
                options: [],
                range: range,
                withTemplate: "[redacted]"
            )
        }
        // Collapse control characters and newlines into single spaces.
        var cleaned = ""
        cleaned.reserveCapacity(min(text.count, limit))
        var prevSpace = true
        for scalar in text.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                if !prevSpace {
                    cleaned.append(" ")
                    prevSpace = true
                }
            } else if scalar == " " {
                if !prevSpace {
                    cleaned.append(" ")
                    prevSpace = true
                }
            } else {
                cleaned.unicodeScalars.append(scalar)
                prevSpace = false
            }
        }
        let trimmed = cleaned.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return "Transport error"
        }
        if trimmed.count > limit {
            let idx = trimmed.index(trimmed.startIndex, offsetBy: max(1, limit - 1))
            return String(trimmed[..<idx]).trimmingCharacters(in: .whitespaces) + "…"
        }
        return trimmed
    }
}
