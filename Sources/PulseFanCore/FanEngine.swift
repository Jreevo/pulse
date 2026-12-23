import Foundation

public enum FanState: Int {
    case automatic          // macOS decides
    case holding            // at the chosen speed
    case cooling            // too hot: full speed until it recovers
    case stoppedConflict    // something else kept changing the fans, so Pulse let go
    case stoppedFault       // a sensor or fan stopped responding, so Pulse let go
    case releasing          // letting go hasn't worked yet; still trying
}

public enum FanError: String, Error {
    case badSpeed = "That isn't a valid fan speed."
    case unreadable = "The fans or the temperature sensor couldn't be read, so nothing was changed."
    case refused = "Your Mac refused the fan change."
    case notReleased = "Your Mac hasn't taken the fans back yet. Pulse's helper keeps trying."
}

/// Holds the fans at a chosen speed, and lets go whenever that might not be safe.
/// Runs inside the root helper, so its rules hold even if the app misbehaves. Not thread-safe.
public final class FanEngine {
    public static let hot = 95.0, recovered = 85.0
    /// All counted in ticks (2 s each).
    static let faultLimit = 3, stallLimit = 10, conflictLimit = 5, conflictWindow = 30

    public var state: FanState { controlled.isEmpty || isHolding ? settled : .releasing }
    public var isHolding: Bool { settled == .holding || settled == .cooling }
    /// A failed release is retried on every tick; a fan must never stay stuck.
    public var releasePending: Bool { !isHolding && !controlled.isEmpty }

    private let hardware: FanHardware
    /// Saves which fans are held (empty: none), so a restarted helper can release them after a crash.
    private let record: ([Int]) -> Bool
    private var settled = FanState.automatic
    /// Fans that aren't confirmed to be back with macOS.
    private var controlled: [Int]
    private var fraction = 0.0
    private var clock = 0, faults = 0, stalled = 0
    private var conflicts: [Int] = []

    /// `leftover`: fans a crashed helper was holding. They're released right away.
    public init(hardware: FanHardware, leftover: [Int] = [], record: @escaping ([Int]) -> Bool = { _ in true }) {
        self.hardware = hardware
        self.record = record
        controlled = leftover
        if !leftover.isEmpty { release() }
    }

    public func set(_ fraction: Double) throws {
        guard fraction.isFinite, (0...1).contains(fraction) else { throw FanError.badSpeed }
        guard let fans = hardware.fans(), let temperature = hardware.temperature() else { throw FanError.unreadable }
        let ids = Set(controlled).union(fans.map(\.id)).sorted()
        // Without this note a crash could leave the fans held forever, so it comes first.
        guard record(ids) else { throw FanError.refused }
        // Changing speed doesn't excuse interference or a stuck fan, so those counts only start over with a new hold.
        if !isHolding { conflicts = []; stalled = 0; settled = .holding }
        controlled = ids
        self.fraction = fraction
        faults = 0
        updateCooling(temperature)
        guard apply(fans) else { throw release() ? FanError.refused : FanError.notReleased }
    }

    /// Hands the fans back to macOS. Does nothing if Pulse isn't holding any.
    @discardableResult
    public func release(as newState: FanState = .automatic) -> Bool {
        settled = newState
        guard !controlled.isEmpty else { return true }
        controlled = controlled.filter { !hardware.release($0) }   // tries every fan even if one fails
        _ = record(controlled)
        return controlled.isEmpty
    }

    /// Call every 2 seconds while holding, or while a release is pending.
    public func tick() {
        if releasePending { release(as: settled); return }
        guard isHolding else { return }
        clock += 1

        guard let fans = hardware.fans(), let temperature = hardware.temperature() else {
            faults += 1
            if faults >= Self.faultLimit { release(as: .stoppedFault) }
            return
        }
        faults = 0

        // A fan far below its target for this long isn't spinning up any more.
        let slow = fans.contains { $0.rpm < wanted($0) * 0.5 }
        stalled = slow ? stalled + 1 : 0
        if stalled >= Self.stallLimit { release(as: .stoppedFault); return }

        let drifted = fans.contains { fan in
            guard let target = hardware.manualTarget(fan.id) else { return true }
            return abs(target - wanted(fan)) > 50
        }
        // One reset is normal (waking from sleep). Repeated ones mean another fan app.
        if drifted { conflicts.append(clock) }
        conflicts.removeAll { clock - $0 >= Self.conflictWindow }
        if conflicts.count >= Self.conflictLimit { release(as: .stoppedConflict); return }

        let before = settled
        updateCooling(temperature)
        if drifted || settled != before, !apply(fans) { release(as: .stoppedFault) }
    }

    private func updateCooling(_ temperature: Double) {
        let pressure = hardware.underThermalPressure()
        if pressure || temperature >= Self.hot { settled = .cooling }
        else if temperature < Self.recovered { settled = .holding }
    }

    private func wanted(_ fan: FanReading) -> Double { fan.rpm(at: settled == .cooling ? 1 : fraction) }

    private func apply(_ fans: [FanReading]) -> Bool {
        fans.allSatisfy { hardware.hold($0.id, at: wanted($0)) }
    }
}
