import XCTest
@testable import Pulse

final class RemoteTests: XCTestCase {
    func testReadsAReportAndIgnoresAnythingElse() throws {
        let r = try XCTUnwrap(RemoteReading(line: "PULSE1 42.5 8589934592 25769803776 154547634176"))
        XCTAssertEqual(r.cpu, 0.425)
        XCTAssertEqual(r.memoryFraction, 1.0 / 3, accuracy: 0.001)
        for bad in ["", "Welcome to AI!", "PULSE1 42", "PULSE1 -5 1 2 3", "PULSE1 101 1 2 3", "PULSE1 5 1 0 3", "PULSE1 x 1 2 3"] {
            XCTAssertNil(RemoteReading(line: bad), bad)
        }
    }

    func testOnlyPlainHostsReachSSH() {
        for good in ["ai", "ai@ai", "me@192.0.2.20", "ai.example.ts.net", " ai "] { XCTAssertNotNil(RemoteComputer.validTarget(good), good) }
        for bad in ["", "-oProxyCommand=x", "a b", "x@-oFoo", "-x@ai", "ai;ls", "$(x)", "a@b@c"] { XCTAssertNil(RemoteComputer.validTarget(bad), bad) }
    }

    func testTailscaleListKeepsOnlyOwnComputers() {
        let json = """
        {"BackendState":"Running","Self":{"HostName":"Me","DNSName":"me.x.ts.net.","OS":"macOS","UserID":1,"Online":true},"Peer":{
        "a":{"HostName":"AI","DNSName":"ai.x.ts.net.","OS":"macOS","UserID":1,"Online":true},
        "b":{"HostName":"server","DNSName":"server.x.ts.net.","OS":"linux","UserID":1,"Online":false},
        "c":{"HostName":"localhost","DNSName":"iphone.x.ts.net.","OS":"iOS","UserID":1,"Online":true},
        "e":{"Strange":true},
        "d":{"HostName":"theirs","DNSName":"theirs.y.ts.net.","OS":"macOS","UserID":2,"Online":true}}}
        """
        let hosts = Tailscale.sshHosts(config: "Host ai *.internal # not this\n  HostName ai\n  User ai\nhost=Box\n")
        XCTAssertEqual(hosts, ["ai", "box"])
        let found = Tailscale.computers(from: Data(json.utf8), sshHosts: hosts)
        XCTAssertEqual(found.map(\.target), ["ai", "server.x.ts.net"])
        XCTAssertEqual(found.map(\.online), [true, false])
        XCTAssertEqual(found.map(\.address), ["ai.x.ts.net", "server.x.ts.net"], "always Tailscale's own address")
        XCTAssertTrue(Tailscale.computers(from: Data(json.replacingOccurrences(of: "Running", with: "Stopped").utf8), sshHosts: []).isEmpty)
    }

    /// Asks the real ssh what it would do with a hostile or unusual config.
    func testSSHConfigCannotRedirectOrShareTheConnection() throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-test-\(UUID().uuidString)")
        try "Host ai\n HostName elsewhere.example\n User robot\n ProxyJump other\n ControlMaster auto\n ControlPath /tmp/x\n RemoteCommand rm\n StdinNull yes\n UserKnownHostsFile none\n"
            .write(to: config, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: config) }
        let computer = RemoteComputer(target: "ai", name: "AI", source: .tailscale, address: "ai.x.ts.net")
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G", "-F", config.path] + RemoteConnection.arguments(for: computer)
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let settings = Set(text.split(separator: "\n").map(String.init))
        for expected in ["hostname ai.x.ts.net", "user robot", "controlmaster false", "stdinnull no", "batchmode yes", "stricthostkeychecking accept-new"] {
            XCTAssertTrue(settings.contains(expected), "\(expected)\n\(text)")
        }
        XCTAssertFalse(settings.contains { $0.hasPrefix("proxyjump ") || $0.hasPrefix("proxycommand ") || $0.hasPrefix("remotecommand ") || $0.contains("/tmp/x") }, text)
        XCTAssertTrue(text.contains("known_hosts"))
    }

    func testReadingsSurviveBrokenUpOutputAndFloods() {
        let parser = RemoteConnection.LineParser()
        XCTAssertNil(parser.latest(in: Data("Welcome!\nPULSE1 5 1 ".utf8), now: 0))
        XCTAssertEqual(parser.latest(in: Data("4 9\n".utf8), now: 0.1)?.cpu, 0.05)
        XCTAssertNil(parser.latest(in: Data("PULSE1 6 1 4 9\n".utf8), now: 0.5), "at most one a second")
        XCTAssertEqual(parser.latest(in: Data("PULSE1 7 1 4 9\nPULSE1 8 1 4 9\n".utf8), now: 2)?.cpu, 0.08)
        XCTAssertNil(parser.latest(in: Data(repeating: 65, count: 1_000_000), now: 9))
        XCTAssertEqual(parser.latest(in: Data("\nPULSE1 9 1 4 9\n".utf8), now: 10)?.cpu, 0.09)
    }

    /// Runs the real script on this Mac and checks it agrees with Pulse's own sensors.
    func testScriptReportsThisMac() throws {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-s"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { process.terminate() }
        input.fileHandleForWriting.write(Data(RemoteReading.script.utf8))
        try input.fileHandleForWriting.close()
        var data = Data()
        let gotLine = expectation(description: "a full line")
        gotLine.assertForOverFulfill = false
        output.fileHandleForReading.readabilityHandler = { handle in
            let more = handle.availableData
            DispatchQueue.main.async { data += more; if data.contains(10) { gotLine.fulfill() } }
            if more.isEmpty { handle.readabilityHandler = nil }
        }
        wait(for: [gotLine], timeout: 15)
        let text = String(decoding: data, as: UTF8.self)
        let reading = try XCTUnwrap(text.split(separator: "\n").first.flatMap { RemoteReading(line: String($0)) }, text)
        let own = MemorySensor().read()
        XCTAssertEqual(reading.memoryTotal, own.total)
        XCTAssertEqual(reading.memoryFraction, own.fraction, accuracy: 0.1)
        XCTAssertGreaterThan(reading.diskFree, 0)
    }

    @MainActor
    func testChoicesAreRemembered() throws {
        let suite = "com.cernvo.pulse.unit-tests.remote"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = RemoteComputers(defaults: defaults)
        XCTAssertTrue(first.entries.isEmpty)
        XCTAssertFalse(first.add("-oProxyCommand=x"))
        XCTAssertTrue(first.add("me@studio.local"))
        let second = RemoteComputers(defaults: defaults)
        XCTAssertEqual(second.entries.map(\.computer.name), ["studio.local"])
        second.setShown(second.known[0], false)
        let third = RemoteComputers(defaults: defaults)
        XCTAssertTrue(third.entries.isEmpty)
        XCTAssertEqual(third.known.count, 1, "switched off, not lost")
        third.remove(third.known[0])
        XCTAssertTrue(RemoteComputers(defaults: defaults).known.isEmpty)
    }
}
