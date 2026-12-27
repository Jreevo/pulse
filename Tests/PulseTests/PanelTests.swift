import XCTest
import SwiftUI
@testable import Pulse

final class PanelTests: XCTestCase {
    func testInstaBoxAttention() throws {
        func warning(_ cost: String) throws -> Bool {
            let json = """
            {"machines":1,"snapshots":0,"limits":{"maxMachines":2},"cost":{\(cost)}}
            """
            return try JSONDecoder().decode(InstaBoxReading.self, from: Data(json.utf8)).needsAttention
        }
        XCTAssertFalse(try warning(""))
        XCTAssertFalse(try warning(#""creditRemainingUSD":0,"allowanceUSD":0"#))
        XCTAssertFalse(try warning(#""starts":{"nextStartUSD":0}"#))
        XCTAssertTrue(try warning(#""starts":{"nextStartBlocked":true}"#))
        XCTAssertTrue(try warning(#""starts":{"nextStartUSD":0.05}"#))
        XCTAssertTrue(try warning(#""creditRemainingUSD":0,"allowanceUSD":25"#))
        XCTAssertTrue(try warning(#""overageUSD":1"#))
    }

    // No panelOpened calls: no network connections, login items or hardware changes.
    @MainActor
    func testSelectedPageFitsAndRespectsScreenLimit() async throws {
        let suite = "PulsePanelTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let computers = RemoteComputers(defaults: defaults)
        let displays = DisplayController(defaults: defaults)
        let panel = PanelView(
            monitor: SystemMonitor(), monitors: MonitorController(switcher: MonitorSwitcher(displays: displays)),
            fans: FanController(), computers: computers, boat: BoatAccount(), instaBox: InstaBoxAccount(),
            actions: PanelActions(openActivityMonitor: {}, openSettings: {}, quit: {}), maximumHeight: 700
        )

        func size(_ limit: CGFloat = 700) -> CGSize {
            var view = panel
            view.maximumHeight = limit
            let host = NSHostingController(rootView: view.defaultAppStorage(defaults))
            host.sizingOptions = .preferredContentSize
            host.view.layoutSubtreeIfNeeded()
            return host.view.fittingSize
        }

        XCTAssertEqual(PanelTab.allCases.map(\.title), ["This Mac", "Remote", "Controls"])
        let initial = size()
        XCTAssertEqual(initial.width, 340, accuracy: 1)
        XCTAssertGreaterThan(initial.height, 400)
        XCTAssertLessThan(initial.height, 700)
        XCTAssertEqual(size(300).height, 300, accuracy: 1)
        defaults.set(PanelTab.remote.rawValue, forKey: "panelTab")
        // Keep this same page mounted while discoveries arrive and disappear.
        let host = NSHostingController(rootView: panel.defaultAppStorage(defaults))
        host.sizingOptions = .preferredContentSize
        // SwiftUI schedules observed-object updates on the main run loop.
        func expectHeight(_ expected: CGFloat, line: UInt = #line) async throws {
            for _ in 0..<100 {
                host.view.layoutSubtreeIfNeeded()
                if abs(host.view.fittingSize.height - expected) <= 1 { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(host.view.fittingSize.height, expected, accuracy: 1, line: line)
        }
        let empty = host.view.fittingSize
        XCTAssertLessThan(empty.height, initial.height)
        XCTAssertGreaterThan(empty.height, 110)
        for i in 0..<35 { XCTAssertTrue(computers.add("test-\(i).local")) }
        try await expectHeight(700)
        XCTAssertEqual(size(380).height, 380, accuracy: 1)
        for entry in computers.entries { computers.remove(entry.computer) }
        try await expectHeight(empty.height)
        defaults.set(PanelTab.controls.rawValue, forKey: "panelTab")
        XCTAssertLessThanOrEqual(size().height, 700)
        defaults.set(PanelTab.thisMac.rawValue, forKey: "panelTab")
        XCTAssertEqual(size().height, initial.height, accuracy: 1)
    }
}
