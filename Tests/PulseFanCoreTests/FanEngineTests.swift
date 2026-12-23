import XCTest
@testable import PulseFanCore

private final class FakeFans: FanHardware {
    var readings: [FanReading]? = [
        FanReading(id: 0, rpm: 2000, minimum: 1350, maximum: 6250),
        FanReading(id: 1, rpm: 2000, minimum: 1350, maximum: 6750),
    ]
    var targets: [Int: Double] = [:]
    var degrees: Double? = 60
    var jammed = false
    var refuseHold = Set<Int>(), refuseRelease = Set<Int>()

    func fans() -> [FanReading]? { readings }
    func manualTarget(_ fan: Int) -> Double? { targets[fan] }
    func hold(_ fan: Int, at rpm: Double) -> Bool {
        if refuseHold.contains(fan) { return false }
        targets[fan] = rpm
        if !jammed, let i = readings?.firstIndex(where: { $0.id == fan }) { readings![i].rpm = rpm }
        return true
    }
    func release(_ fan: Int) -> Bool {
        if refuseRelease.contains(fan) { return false }
        targets[fan] = nil
        return true
    }
    var pressure = false
    func temperature() -> Double? { degrees }
    func underThermalPressure() -> Bool { pressure }
}

final class FanEngineTests: XCTestCase {
    private var fans = FakeFans()
    private var recorded: [[Int]] = []
    private var canRecord = true
    private lazy var engine = FanEngine(hardware: fans) { [unowned self] in recorded.append($0); return canRecord }

    func testSpeedIsAShareOfEachFansOwnRange() throws {
        try engine.set(0)
        XCTAssertEqual(fans.targets, [0: 1350, 1: 1350])
        try engine.set(0.5)
        XCTAssertEqual(fans.targets, [0: 3800, 1: 4050])
        try engine.set(1)
        XCTAssertEqual(fans.targets, [0: 6250, 1: 6750])
        XCTAssertEqual(engine.state, .holding)
    }

    func testBadSpeedsChangeNothing() {
        for bad in [-0.1, 1.1, .nan, .infinity] { XCTAssertThrowsError(try engine.set(bad)) }
        XCTAssertTrue(fans.targets.isEmpty)
        XCTAssertEqual(engine.state, .automatic)
    }

    func testRefusesWithoutATemperatureReading() {
        fans.degrees = nil
        XCTAssertThrowsError(try engine.set(0.5))
        XCTAssertTrue(fans.targets.isEmpty)
    }

    func testReleaseGivesEveryFanBack() throws {
        try engine.set(0.5)
        XCTAssertTrue(engine.release())
        XCTAssertTrue(fans.targets.isEmpty)
        XCTAssertEqual(recorded, [[0, 1], []])
        XCTAssertEqual(engine.state, .automatic)
    }

    func testHotChipForcesFullSpeedUntilItRecovers() throws {
        try engine.set(0)
        fans.degrees = 95; engine.tick()
        XCTAssertEqual(engine.state, .cooling)
        XCTAssertEqual(fans.targets, [0: 6250, 1: 6750])
        fans.degrees = 90; engine.tick()
        XCTAssertEqual(engine.state, .cooling, "stays at full speed until properly cool")
        fans.degrees = 84; engine.tick()
        XCTAssertEqual(engine.state, .holding)
        XCTAssertEqual(fans.targets, [0: 1350, 1: 1350])
    }

    func testChoosingASlowSpeedWhileHotStillCools() throws {
        fans.degrees = 97
        try engine.set(0)
        XCTAssertEqual(fans.targets, [0: 6250, 1: 6750])
        fans.degrees = 90
        try engine.set(0.1)
        XCTAssertEqual(fans.targets, [0: 6250, 1: 6750])
    }

    func testLosingTheSensorHandsBackControl() throws {
        try engine.set(0)
        fans.degrees = nil
        engine.tick(); engine.tick()
        XCTAssertEqual(engine.state, .holding, "a brief glitch is tolerated")
        engine.tick()
        XCTAssertEqual(engine.state, .stoppedFault)
        XCTAssertTrue(fans.targets.isEmpty)
    }

    func testOneResetIsReappliedLikeAfterSleep() throws {
        try engine.set(0.5)
        fans.targets = [:]
        engine.tick()
        XCTAssertEqual(fans.targets, [0: 3800, 1: 4050])
        XCTAssertEqual(engine.state, .holding)
    }

    func testRepeatedInterferenceStops() throws {
        try engine.set(0.5)
        for _ in 0..<5 { fans.targets[0] = 2000; engine.tick() }
        XCTAssertEqual(engine.state, .stoppedConflict)
        XCTAssertTrue(fans.targets.isEmpty)
        engine.tick()
        XCTAssertTrue(fans.targets.isEmpty, "stays stopped")
    }

    func testPartialRefusalReleasesTheOtherFan() {
        fans.refuseHold = [1]
        XCTAssertThrowsError(try engine.set(0.5))
        XCTAssertTrue(fans.targets.isEmpty)
        XCTAssertFalse(engine.isHolding)
    }

    func testFailedReleaseIsRetried() throws {
        try engine.set(0.5)
        fans.refuseRelease = [0]
        XCTAssertFalse(engine.release())
        XCTAssertEqual(fans.targets, [0: 3800], "the other fan is still released")
        XCTAssertEqual(engine.state, .releasing, "never claims macOS is in control before it is")
        XCTAssertEqual(recorded.last, [0], "a restarted helper would still release it")
        fans.refuseRelease = []
        engine.tick()
        XCTAssertTrue(fans.targets.isEmpty)
        XCTAssertEqual(engine.state, .automatic)
        XCTAssertEqual(recorded.last, [])
    }

    func testWithoutACrashRecordNothingIsHeld() {
        canRecord = false
        XCTAssertThrowsError(try engine.set(0.5))
        XCTAssertTrue(fans.targets.isEmpty)
    }

    func testRestartAfterACrashReleasesExactlyTheRecordedFans() {
        fans.targets = [0: 3800, 1: 4050, 2: 1000]
        fans.readings = nil   // even if the fans can't be listed
        let restarted = FanEngine(hardware: fans, leftover: [0, 1])
        XCTAssertEqual(fans.targets, [2: 1000])
        XCTAssertEqual(restarted.state, .automatic)
    }

    func testOnlyAnIntactCrashRecordIsTrusted() {
        XCTAssertEqual(FanHelper.parseRecord(FanHelper.recordText([0, 1])), [0, 1])
        for damaged in ["", ".", "|.", "0 1", "0 1.", "0 1|0 1", "0 0|0 0.", "0 0|0 1.", "0 1|0 x.", "0 12|0 12.", "0", "garbage"] { XCTAssertNil(FanHelper.parseRecord(damaged), damaged) }
    }

    func testReleaseTouchesNothingPulseIsNotHolding() {
        fans.targets = [0: 3000]   // another fan app's
        XCTAssertTrue(engine.release())
        XCTAssertEqual(fans.targets, [0: 3000])
    }

    func testOccasionalInterferenceAlsoStops() throws {
        try engine.set(0.5)
        for i in 0..<25 where engine.isHolding {
            if i % 3 == 0 { fans.targets[1] = 2000 }
            if i % 4 == 0 { try engine.set(0.5) }   // changing speed must not reset the count
            if i % 3 == 0 { fans.targets[1] = 2000 }
            engine.tick()
        }
        XCTAssertEqual(engine.state, .stoppedConflict)
    }

    func testAStuckFanHandsBackControl() throws {
        fans.jammed = true
        fans.readings![1].rpm = 0
        try engine.set(0.3)
        for _ in 0..<9 { engine.tick() }
        XCTAssertEqual(engine.state, .holding, "allows time to spin up")
        engine.tick()
        XCTAssertEqual(engine.state, .stoppedFault)
        XCTAssertTrue(fans.targets.isEmpty)
    }

    func testChangingSpeedDoesNotHideAStuckFan() throws {
        fans.jammed = true
        fans.readings![1].rpm = 0
        try engine.set(0.3)
        for i in 0..<10 { if i % 3 == 0 { try engine.set(0.4) }; engine.tick() }
        XCTAssertEqual(engine.state, .stoppedFault)
    }

    func testFailedStartThatCannotLetGoSaysSo() {
        fans.refuseHold = [1]; fans.refuseRelease = [0]
        XCTAssertThrowsError(try engine.set(0.5)) { XCTAssertEqual($0 as? FanError, .notReleased) }
        XCTAssertEqual(engine.state, .releasing)
    }

    func testThermalPressureForcesFullSpeed() throws {
        try engine.set(0)
        fans.pressure = true; engine.tick()
        XCTAssertEqual(engine.state, .cooling)
        XCTAssertEqual(fans.targets, [0: 6250, 1: 6750])
        fans.pressure = false; engine.tick()
        XCTAssertEqual(engine.state, .holding)
    }
}
