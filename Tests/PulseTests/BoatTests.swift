import XCTest
@testable import Pulse

final class BoatTests: XCTestCase {
    private let limits = """
    {"activeSandboxes":3,"maxActiveSandboxes":100,"canStart":true,"creditSecondsPerDollar":100000,"last24hUsageSeconds":17276,
    "starts":{"day":{"limit":200,"remaining":185,"used":15},"hour":{"limit":60,"remaining":54,"used":6},"minute":{"limit":12,"remaining":12,"used":0}},
    "subscriptionCancelAtPeriodEnd":false,"subscriptionCurrentPeriodEnd":"2027-01-24T04:18:26.000Z",
    "subscriptionQuotaSeconds":2000000,"subscriptionRemainingSeconds":1999061,"wallet":{"balanceDollars":0}}
    """
    private let snapshots = #"{"savedAllowance":{"included":10,"pricePerExtraDailyDollars":0.0448,"used":2},"snapshots":[]}"#
    private let now = ISO8601DateFormatter().date(from: "2026-12-24T04:18:26Z")!

    private func output(_ text: String, status: Int32 = 0) -> CommandOutput { CommandOutput(status: status, data: Data(text.utf8)) }
    private func read(_ limits: String) throws -> BoatReading {
        try XCTUnwrap(BoatReading(limits: Data(limits.utf8), snapshots: Data(snapshots.utf8), now: now))
    }

    func testReadsEveryLimit() throws {
        let r = try read(limits)
        XCTAssertEqual(BoatReading.dollars(r.dollarsUsed), "$0.01")
        XCTAssertEqual(BoatReading.dollars(r.planDollars), "$20")
        XCTAssertEqual([r.day, r.hour, r.minute, r.machines, r.snapshots],
                       [.init(used: 15, limit: 200), .init(used: 6, limit: 60), .init(used: 0, limit: 12),
                        .init(used: 3, limit: 100), .init(used: 2, limit: 10)])
        XCTAssertEqual(r.extraSnapshotDollars, 0.0448)
    }

    func testRemoteWarningWhenPlanRunsOutOrStartsAreBlocked() throws {
        var reading = try read(limits)
        XCTAssertFalse(reading.needsAttention)
        reading.secondsLeft = 0
        XCTAssertTrue(reading.needsAttention)
        reading.planSeconds = 0
        XCTAssertFalse(reading.needsAttention)
        reading.canStart = false
        XCTAssertTrue(reading.needsAttention)
    }

    func testForecast() throws {
        // 31 days at 17,276 seconds a day, 100,000 seconds to the dollar: $19.99 - $5.36.
        XCTAssertEqual(try read(limits).forecast, "At this pace, about $14 left at renewal")
        let heavy = try read(limits.replacingOccurrences(of: "17276", with: "199906.1"))
        let tenDays = BoatReading.day(now.addingTimeInterval(10 * 86_400))
        XCTAssertEqual(heavy.forecast, "At this pace, the plan runs out around \(tenDays)")
        let spent = try read(limits.replacingOccurrences(of: "1999061", with: "-50"))
        XCTAssertEqual(spent.forecast, "Plan used up. More comes out of your Boat wallet ($0).")
        XCTAssertEqual(spent.fractionUsed, 1)
    }

    func testSaysWhyItCannotRead() {
        func problem(_ a: CommandOutput?) -> BoatAccount.Problem? {
            if case .failure(let why) = BoatAccount.result(a, output(snapshots)) { return why }
            return nil
        }
        XCTAssertNil(problem(output(limits)))
        XCTAssertEqual(problem(output(#"{"code":"unauthorized","error":"not signed in","status":401}"#, status: 1)), .signedOut)
        XCTAssertEqual(problem(output(#"{"error":"could not reach the Boat API"}"#, status: 1)), .unreachable)
        XCTAssertEqual(problem(nil), .unreachable)
        XCTAssertEqual(problem(output("{}")), .unreadable)
    }

    func testMissingSnapshotsDoNotHideTheRest() throws {
        for bad in [nil, output("{}"), output(snapshots, status: 1)] {
            let r = try BoatAccount.result(output(limits), bad).get()
            XCTAssertNil(r.snapshots)
            XCTAssertEqual(r.machines.used, 3)
        }
    }

    func testStopsToolsThatHang() throws {
        let start = Date()
        let result = try XCTUnwrap(CommandOutput.of("/bin/sleep", ["20"], timeout: 0.5))
        XCTAssertNotEqual(result.status, 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertNil(CommandOutput.of("/nonexistent/tool", [], timeout: 1))
    }
}
