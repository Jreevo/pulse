import XCTest
import SwiftUI
@testable import Pulse

final class InstaBoxTests: XCTestCase {
    private let sample = """
    {"org":{"tier":"pro"},"machines":4,"snapshots":2,"allocatedDiskGiB":80,
    "limits":{"maxMachines":500,"maxSnapshots":0,"unlimited":["maxSnapshots"]},"cost":{"running":2,"periodEnd":"2027-01-01T00:00:00Z",
    "costUSD":0.02695,"allowanceUSD":5,"creditRemainingUSD":4.97305,"overageUSD":0,"includedDiskGiB":200,
    "starts":{"nextStartUSD":0,"windows":[{"window":"day","used":7,"max":500,"calendar":true},
    {"window":"hour","used":1,"max":200},{"window":"minute","used":0,"max":30}]}}}
    """

    private func read(_ text: String) throws -> InstaBoxReading {
        try InstaBoxAccount.result(CommandOutput(status: 0, data: Data(text.utf8))).get()
    }

    func testTotalsAndCalendar() throws {
        let r = try read(sample)
        XCTAssertEqual(r.heading, "Pro · Through Dec 31")
        XCTAssertEqual(r.summary, "2 running · 2 snapshots")
        XCTAssertEqual(r.machines, 4)
        XCTAssertEqual(r.limits.maxMachines, 500)
        XCTAssertEqual(r.allocatedDiskGiB, 80)
        XCTAssertEqual(r.cost?.includedDiskGiB, 200)
        XCTAssertEqual(BoatReading.dollars(try XCTUnwrap(r.cost?.costUSD)), "$0.03")
        XCTAssertEqual(r.cost?.starts?.windows?.map(\.title), ["Today (UTC)", "Last hour", "Last minute"])
        XCTAssertEqual(r.cost?.starts?.windows?.compactMap(\.max), [500, 200, 30])
        XCTAssertEqual(r.cost?.starts?.windows?.map(\.used), [7, 1, 0])
        XCTAssertEqual(try read(sample.replacingOccurrences(of: "true", with: "false")).cost?.starts?.windows?.first?.title, "Last 24 hours")
    }

    func testFreePlanWithoutBillingOrStarts() throws {
        let r = try read(#"{"org":{"tier":"free"},"machines":1,"snapshots":1,"allocatedDiskGiB":20,"limits":{"maxMachines":1,"maxSnapshots":5},"cost":{"running":0}}"#)
        XCTAssertNil(r.cost?.allowanceUSD)
        XCTAssertEqual(r.heading, "Free")
        XCTAssertEqual(r.summary, "0 running · 1 of 5 snapshots")
    }

    func testIncludedStartsAndPaidMaximum() throws {
        let text = sample.replacingOccurrences(of: #""used":7,"max":500"#, with: #""used":5,"included":5,"max":500"#)
        let starts = try XCTUnwrap(read(text).cost?.starts)
        XCTAssertEqual(starts.windows?.first?.allowance, 5)
        XCTAssertFalse(starts.blocked)
        XCTAssertTrue(try XCTUnwrap(read(text.replacingOccurrences(of: #""max":500"#, with: #""max":5"#)).cost?.starts).blocked)
        XCTAssertEqual(InstaBoxReading.money(0.004), "<$0.01")
    }

    func testSparseUsageAndHardLimits() throws {
        let r = try read(#"{"machines":0,"snapshots":0,"limits":{"maxMachines":0,"maxStoredGiB":200,"maxSnapshots":0}}"#)
        XCTAssertEqual(r.machineLimit, 0)
        XCTAssertEqual(r.storageLimit, 200)
        XCTAssertEqual(r.summary, "0 of 0 snapshots")
        let sparse = try read(#"{"machines":0,"snapshots":0,"limits":{"maxMachines":0,"unlimited":["maxMachines"]},"cost":{"starts":{"windows":[{"window":"hour","used":1,"included":2}]}}}"#)
        XCTAssertNil(sparse.machineLimit)
        XCTAssertEqual(sparse.cost?.starts?.windows?.first?.allowance, 2)
    }

    func testStartWarningsWithoutMetersAndFractionalDate() throws {
        let r = try read(#"{"machines":0,"snapshots":0,"limits":{"maxMachines":1},"cost":{"periodEnd":"2027-01-01T00:00:00.123Z","starts":{"windows":[],"nextStartBlocked":true}}}"#)
        XCTAssertEqual(r.cost?.starts?.blocked, true)
        XCTAssertEqual(r.heading, "Account · Through Dec 31")
    }

    func testFailures() {
        XCTAssertEqual(InstaBoxAccount.result(nil), .failure(.unreachable))
        XCTAssertEqual(InstaBoxAccount.result(.init(status: 3, data: Data())), .failure(.signedOut))
        XCTAssertEqual(InstaBoxAccount.result(.init(status: 0, data: Data("{}".utf8))), .failure(.unreadable))
    }

    @MainActor
    func testRenderCard() throws {
        let path = ProcessInfo.processInfo.environment["PULSE_INSTABOX_PREVIEW"]
        let value: InstaBoxReading
        if path != nil {
            value = try InstaBoxAccount.result(CommandOutput.of(InstaBoxAccount.tool, ["usage", "--json"], timeout: 10)).get()
        } else {
            value = try read(sample)
        }
        let card = InstaBoxContent(reading: value, problem: nil, live: true)
            .padding(12).frame(width: 340).font(.system(size: 12))
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: card)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, 680)
        XCTAssertGreaterThan(image.height, 150)
        if let path {
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: path))
        }
    }
}
