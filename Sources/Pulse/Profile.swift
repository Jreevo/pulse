import Foundation
// Opt-in per-tick timing for performance work: run the binary with PULSE_PROFILE=1 and it prints
// average milliseconds per tick for each sensor and the menu bar render every 20 ticks (stderr).
// Zero cost when the variable isn't set.
enum Prof {
    static let on = ProcessInfo.processInfo.environment["PULSE_PROFILE"] != nil
    static var totals: [String: Double] = [:]
    static var ticks = 0
    @discardableResult static func t<T>(_ name: String, _ body: () -> T) -> T {
        guard on else { return body() }
        let s = DispatchTime.now().uptimeNanoseconds
        let r = body()
        totals[name, default: 0] += Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6
        return r
    }
    static func tick() {
        guard on else { return }
        ticks += 1
        if ticks % 20 == 0 {
            let line = totals.sorted { $0.value > $1.value }.map { String(format: "%@=%.2fms", $0.key, $0.value / 20) }.joined(separator: " ")
            FileHandle.standardError.write(("PROF per tick: " + line + "\n").data(using: .utf8)!)
            totals = [:]
        }
    }
}
