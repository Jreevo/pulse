import XCTest
import PulseFanCore
@testable import Pulse

final class MonitorTests: XCTestCase {
    private let mac = CGRect(x: 0, y: 55, width: 2064, height: 1292)

    func testLastWorkingScreenIsNeverTurnedOff() {
        XCTAssertTrue(DisplayController.leavesAScreen(usable: [1, 2, 5], turningOff: [2, 5]))
        XCTAssertFalse(DisplayController.leavesAScreen(usable: [2], turningOff: [2]))
        XCTAssertFalse(DisplayController.leavesAScreen(usable: [2, 5], turningOff: [2, 5]))
    }

    func testWindowsFitTheRemainingScreen() {
        XCTAssertEqual(WindowMover.fit(CGRect(x: -1350, y: 55, width: 3414, height: 1409), in: mac), mac)
        XCTAssertEqual(WindowMover.fit(CGRect(x: 820, y: -1119, width: 876, height: 830), in: mac),
                       CGRect(x: 820, y: 55, width: 876, height: 830))
    }

    func testIdenticalMonitorsCanBeToldApart() {
        let monitors = [ExternalMonitor(id: "a", display: 1, name: "LG", isOn: true), ExternalMonitor(id: "b", display: 2, name: "LG", isOn: true),
                        ExternalMonitor(id: "c", display: 3, name: "Odyssey", isOn: true)]
        XCTAssertEqual(DisplayController.numbered(monitors).map(\.name), ["LG (1)", "LG (2)", "Odyssey"])
    }

    func testATwinIsNotMistakenForTheMonitorThatIsOff() {
        var record = OffRecord(id: 5, vendor: 1, model: 2, serial: 3, name: "LG", hasTwin: true)
        XCTAssertFalse(record.matches(id: 4, hardware: "1-2-3"), "its twin")
        XCTAssertTrue(record.matches(id: 5, hardware: "1-2-3"))
        XCTAssertFalse(record.matches(id: 5, hardware: "9-9-9"), "ID reused by other hardware")
        record.hasTwin = false
        XCTAssertTrue(record.matches(id: 7, hardware: "1-2-3"), "replugged under a new ID")
    }

    func testMonitorLeftOffByACrashIsStillListed() throws {
        let suite = "com.cernvo.pulse.unit-tests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let record = OffRecord(id: 99, vendor: 1, model: 2, serial: 3, name: "Ghost")
        defaults.set(try JSONEncoder().encode([record]), forKey: "offMonitors")
        XCTAssertTrue(DisplayController(defaults: defaults).monitors().contains(ExternalMonitor(id: record.key, display: 99, name: "Ghost", isOn: false)))
    }
}

final class FanHelperInstallerTests: XCTestCase {
    func testScriptsAreValidShellEvenWithAwkwardPaths() throws {
        let source = "/tmp/Jerry's \"Mac\" $(touch nope)/PulseFanHelper"
        let scripts = [
            FanHelperInstaller.installScript(source: source, digest: "abc", identity: .local),
            FanHelperInstaller.installScript(source: source, digest: "abc", identity: .developer("TEAM123")),
            FanHelperInstaller.removeScript,
        ]
        for script in scripts {
            XCTAssertEqual(try run("/bin/sh", ["-n", "-c", script]).status, 0)
        }
        XCTAssertEqual(try run("/bin/sh", ["-c", "printf %s " + FanHelperInstaller.quoted(source)]).output, source)
    }

    private func run(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
