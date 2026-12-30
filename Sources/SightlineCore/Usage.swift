import CoreFoundation
import Foundation

enum JSONNumber {
    static func isBool(_ value: Any) -> Bool {
        if type(of: value) == Bool.self { return true }
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    static func double(_ value: Any?) -> Double? {
        guard let value, !isBool(value) else { return nil }
        let raw: Double
        if let d = value as? Double { raw = d }
        else if let i = value as? Int { raw = Double(i) }
        else if let i64 = value as? Int64 { raw = Double(i64) }
        else if let number = value as? NSNumber { raw = number.doubleValue }
        else { return nil }
        return raw.isFinite ? raw : nil
    }

    static func nonNegativeInt64(_ value: Any?, cap: Int64 = 1_000_000_000) -> Int64? {
        guard let value, !isBool(value) else { return nil }
        if let i = value as? Int {
            guard i >= 0 else { return nil }
            return min(cap, Int64(i))
        }
        if let i64 = value as? Int64 {
            guard i64 >= 0 else { return nil }
            return min(cap, i64)
        }
        guard let raw = double(value), raw >= 0 else { return nil }
        if raw >= Double(cap) { return cap }
        return Int64(raw.rounded(.towardZero))
    }
}

public enum RouterModel: String, CaseIterable, Codable, Sendable {
    case luna = "gpt-6-luna"
    case terra = "gpt-6.1-terra"
    case sol = "gpt-6.2-sol"
    case astra62 = "gpt-6.2-astra"
    case astra = "gpt-6.3-astra"

    public var label: String {
        switch self {
        case .luna: return "Luna"
        case .terra: return "Terra"
        case .sol: return "Sol"
        case .astra62: return "Astra 6.2"
        case .astra: return "Astra 6.3"
        }
    }

    public var displayName: String {
        switch self {
        case .luna: return "GPT-6 Luna"
        case .terra: return "GPT-6.1 Terra"
        case .sol: return "GPT-6.2 Sol"
        case .astra62: return "GPT-6.2 Astra"
        case .astra: return "GPT-6.3 Astra"
        }
    }

    /// Standard processing prices per million tokens in thousandths of USD.
    /// https://developers.openai.com/api/docs/pricing
    private var standard: (fresh: Int64, cached: Int64, write: Int64, write12h: Int64, output: Int64) {
        switch self {
        case .luna: return (100, 10, 125, 250, 500)
        case .terra: return (1_000, 50, 1_250, 2_500, 5_000)
        case .sol: return (2_000, 100, 2_500, 5_000, 10_000)
        case .astra62, .astra: return (8_000, 400, 10_000, 20_000, 40_000)
        }
    }

    public var standardPrice: String {
        String(format: "$%.2f input · $%.2f output per 1M tokens", locale: Locale(identifier: "en_US_POSIX"),
               Double(standard.fresh) / 1_000, Double(standard.output) / 1_000)
    }

    public func price(_ usage: TokenUsage) -> Int64 {
        price(usage, roundingUp: false)
    }

    func price(_ usage: TokenUsage, roundingUp: Bool) -> Int64 {
        let long = usage.input > 272_000
        let rates = standard
        let fresh = max(0, usage.input - usage.cached - usage.write - usage.write12h)
        let input = fresh * rates.fresh
            + usage.cached * rates.cached
            + usage.write * rates.write
            + usage.write12h * rates.write12h
        let output = usage.output * rates.output
        let total = long ? input * 2 + output * 3 / 2 : input + output
        return (total + (roundingUp ? 999 : 500)) / 1_000
    }
}

public struct TokenUsage: Equatable {
    public let input, cached, write, write12h, output: Int64

    public init(input: Int64, cached: Int64 = 0, write: Int64 = 0, write12h: Int64 = 0, output: Int64 = 0) {
        let clampedInput = min(1_000_000_000, max(0, input))
        let clampedCached = min(clampedInput, max(0, cached))
        let remaining = clampedInput - clampedCached
        let clampedWrite12h = min(remaining, max(0, write12h))
        let clampedWrite = min(remaining - clampedWrite12h, max(0, write))
        self.input = clampedInput
        self.cached = clampedCached
        self.write = clampedWrite
        self.write12h = clampedWrite12h
        self.output = min(1_000_000_000, max(0, output))
    }

    public init(_ object: [String: Any]) {
        func count(_ value: Any?) -> Int64 {
            JSONNumber.nonNegativeInt64(value) ?? 0
        }
        let details = object["input_tokens_details"] as? [String: Any]
        let writeDetails = (details?["cache_write_tokens_details"] as? [String: Any])
            ?? (details?["cache_write_details"] as? [String: Any])
        input = count(object["input_tokens"])
        cached = min(input, count(details?["cached_tokens"]))
        let remaining = input - cached
        let rawWrite = count(details?["cache_write_tokens"])
        let rawWrite30m = count(details?["ttl_30m_tokens"] ?? writeDetails?["ttl_30m_tokens"])
        let rawWrite12h = count(details?["ttl_12h_tokens"] ?? writeDetails?["ttl_12h_tokens"])
        let totalWrite = min(remaining, max(rawWrite, rawWrite30m + rawWrite12h))
        write12h = min(totalWrite, rawWrite12h)
        write = totalWrite - write12h
        output = count(object["output_tokens"])
    }

    static func hasReportedTokens(_ object: [String: Any]) -> Bool {
        JSONNumber.nonNegativeInt64(object["input_tokens"]) != nil
            || JSONNumber.nonNegativeInt64(object["output_tokens"]) != nil
    }
}

public struct UsageRecord: Codable, Identifiable, Equatable {
    public static let priceVersion = "2026-12-30"
    public enum Kind: String, Codable { case live, dictation }
    public let id: UUID
    public let date: Date
    public let kind: Kind
    public var seconds: Double
    public var service: Int64
    public var backend: Int64
    public var estimated: Bool
    public let router: RouterModel
    public let pricing: String
    public var total: Int64 { service + backend }
    public init(id: UUID = UUID(), date: Date = Date(), kind: Kind, seconds: Double,
                service: Int64, backend: Int64 = 0, estimated: Bool = true,
                router: RouterModel = .luna, pricing: String = UsageRecord.priceVersion) {
        self.id = id
        self.date = date
        self.kind = kind
        self.seconds = seconds
        self.service = service
        self.backend = backend
        self.estimated = estimated
        self.router = router
        self.pricing = pricing
    }

    public static func dictation(seconds: Double, date: Date = Date()) -> Self {
        let clamped = seconds.isFinite ? min(max(seconds, 0), 86_400) : 0
        return Self(date: date, kind: .dictation, seconds: clamped,
                    service: Int64((clamped * 4_500 / 60).rounded(.up)))
    }
    public static func money(_ value: Int64, detailed: Bool = false) -> String {
        if value > 0 && value < (detailed ? 100 : 10_000) { return detailed ? "<$0.0001" : "<$0.01" }
        return String(format: detailed ? "$%.4f" : "$%.2f", locale: Locale(identifier: "en_US_POSIX"),
                      Double(value) / 1_000_000)
    }
}

public struct LiveMeter {
    public static let initialization: Int64 = 12_500
    public private(set) var record: UsageRecord
    private var responseIDs: Set<String> = []
    private var billable: Double = 0
    private var video: Double = 0
    private var meteredBillable: Double?
    private var meteredVideo: Double?
    private var last: Double
    private var active: Bool
    private var sharing = false
    private var missingRouterUsage = false
    private var finalized = false

    public init(router: RouterModel, at time: Double, date: Date = Date(), standby: Bool) {
        last = time.isFinite ? time : 0
        active = !standby
        record = UsageRecord(date: date, kind: .live, seconds: 0, service: Self.initialization, router: router)
    }

    /// Interpolate between cumulative server readings. Elapsed time is monotonic.
    public mutating func tick(at time: Double, active newActive: Bool, sharing newSharing: Bool) {
        guard !finalized, time.isFinite else { return }
        let dt = min(max(time - last, 0), 86_400)
        record.seconds += dt
        billable += dt * (active ? 1 : 0.4)
        if sharing && active { video += dt }
        active = newActive
        sharing = newSharing
        last = max(last, time)
        recalculate()
    }

    public mutating func reconcile(_ usage: [String: Any], final: Bool) {
        guard !finalized else { return }
        func valid(_ value: Any?) -> Double? {
            guard let d = JSONNumber.double(value), (0...86_400).contains(d) else { return nil }
            return d
        }
        // seconds is weighted by the provider. Do not add paused_seconds a second time.
        guard let value = valid(usage["seconds"]), value >= (meteredBillable ?? 0) else { return }
        meteredBillable = value
        billable = value
        let actualVideo = valid(usage["video_seconds"])
        if let actualVideo, actualVideo >= (meteredVideo ?? 0) {
            video = actualVideo
            meteredVideo = actualVideo
        }
        if final { finalized = true }
        record.estimated = !final || (video > 0 && actualVideo != meteredVideo) || (video > 0 && actualVideo == nil) || missingRouterUsage
        recalculate()
    }

    public mutating func response(id: String, usage: [String: Any]?, expectsUsage: Bool = true) {
        if !id.isEmpty, responseIDs.contains(id) { return }
        guard let usage, TokenUsage.hasReportedTokens(usage) else {
            if expectsUsage {
                missingRouterUsage = true
                record.estimated = true
            }
            return
        }
        guard !id.isEmpty else {
            missingRouterUsage = true
            record.estimated = true
            return
        }
        responseIDs.insert(id)
        record.backend += record.router.price(TokenUsage(usage))
    }

    private mutating func recalculate() {
        let audio = max(15, billable) * 50_000 / 60
        record.service = Int64((audio + video * 20_000 / 60).rounded())
    }
}

public struct UsageTotals: Equatable {
    public var live: Int64 = 0
    public var dictation: Int64 = 0
    public var backend: Int64 = 0
    public var total: Int64 { live + dictation + backend }
    public init(_ entries: [UsageRecord] = []) {
        for item in entries {
            if item.kind == .live { live += item.service } else { dictation += item.service }
            backend += item.backend
        }
    }
}
