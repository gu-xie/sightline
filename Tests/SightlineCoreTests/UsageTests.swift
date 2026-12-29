import XCTest
@testable import SightlineCore

final class UsageTests: XCTestCase {
    func testReplacingCumulativeMeterAndDeduplicatingResponses() throws {
        var meter = LiveMeter(router: .luna, at: 0, standby: false)
        XCTAssertEqual(meter.record.service, 12_500)
        meter.tick(at: 0, active: true, sharing: true)
        meter.tick(at: 60, active: true, sharing: false)
        meter.tick(at: 120, active: true, sharing: false)
        XCTAssertEqual(meter.record.service, 120_000)
        let tokens: JSONObject = ["input_tokens":1000, "output_tokens":200,
                                  "input_tokens_details":["cached_tokens":100, "cache_write_tokens":200]]
        meter.response(id: "a", usage: tokens)
        meter.response(id: "a", usage: tokens)
        XCTAssertEqual(meter.record.backend, 196)
        XCTAssertEqual(RouterModel.sol.price(TokenUsage(tokens)), 3910)
        XCTAssertEqual(RouterModel.luna.price(TokenUsage(["input_tokens":300_000])), 60_000)
        for _ in 1...3 {
            meter.reconcile(["seconds":90, "paused_seconds":40, "video_seconds":30], final: true)
        }
        XCTAssertEqual(meter.record.service, 85_000)
        XCTAssertFalse(meter.record.estimated)
        XCTAssertEqual(UsageRecord.dictation(seconds: 60).service, 4500)
        XCTAssertEqual(UsageRecord.money(123), "<$0.01")
    }

    func testMeterFallbackAndOrdering() {
        var meter = LiveMeter(router: .sol, at: 0, standby: true)
        meter.tick(at: 60, active: true, sharing: true)
        XCTAssertEqual(meter.record.service, 20_000)
        meter.tick(at: 120, active: false, sharing: false)
        XCTAssertEqual(meter.record.service, 90_000)
        meter.reconcile(["seconds":84], final: false)
        meter.reconcile(["seconds":2], final: true)
        XCTAssertEqual(meter.record.service, 90_000)
        XCTAssertTrue(meter.record.estimated)
    }

    func testUsageAndOperationsJournal() throws {
        let ledger = try Ledger()
        var item = UsageRecord.dictation(seconds: 60)
        try ledger.save(item)
        item.backend = 3000
        try ledger.save(item)
        XCTAssertEqual(try ledger.usage(), [item])
        XCTAssertEqual(try ledger.usage(since: .distantFuture), [])
        XCTAssertEqual(try UsageTotals(ledger.usage()).total, 7500)
        var operation = ThreadOperation(scope: "local", kind: .launch)
        try ledger.save(operation)
        operation.stage = .unknown
        try ledger.save(operation)
        XCTAssertEqual(try ledger.operations(), [operation])
    }

    func testTTL12hCacheWritePricingAndExpectsUsage() {
        let mixed: JSONObject = [
            "input_tokens": 1_000,
            "output_tokens": 200,
            "input_tokens_details": [
                "cached_tokens": 100,
                "cache_write_tokens": 300,
                "ttl_12h_tokens": 200
            ]
        ]
        let usage = TokenUsage(mixed)
        XCTAssertEqual(usage.cached, 100)
        XCTAssertEqual(usage.write, 100)
        XCTAssertEqual(usage.write12h, 200)
        // Luna short: 600*100 + 100*10 + 100*125 + 200*250 + 200*500 = 223_500 -> 224 micro-USD
        XCTAssertEqual(RouterModel.luna.price(usage), 224)
        // Sol short: 600*2000 + 100*100 + 100*2500 + 200*5000 + 200*10000 = 4_460_000 -> 4_460 micro-USD
        XCTAssertEqual(RouterModel.sol.price(usage), 4_460)

        var meter = LiveMeter(router: .luna, at: 0, standby: false)
        meter.response(id: "failed-no-usage", usage: nil, expectsUsage: false)
        meter.response(id: "cancelled-with-usage", usage: mixed, expectsUsage: false)
        meter.reconcile(["seconds": 30], final: true)
        XCTAssertEqual(meter.record.backend, 224)
        XCTAssertFalse(meter.record.estimated)
    }
}
