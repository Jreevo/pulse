import Foundation
import PulseSensorsC

public struct FanReading: Equatable, Identifiable {
    public var id: Int
    public var rpm: Double
    public var minimum: Double
    public var maximum: Double

    public init(id: Int, rpm: Double, minimum: Double, maximum: Double) {
        self.id = id; self.rpm = rpm; self.minimum = minimum; self.maximum = maximum
    }

    /// 0 is the slowest speed the fan supports, 1 the fastest.
    public func rpm(at fraction: Double) -> Double { minimum + min(max(fraction, 0), 1) * (maximum - minimum) }
}

/// What the fan engine needs from the machine; faked in tests.
public protocol FanHardware: AnyObject {
    /// Every fan, or nil if any of them can't be read.
    func fans() -> [FanReading]?
    /// The speed a fan is being held at, or nil if macOS is in charge of it.
    func manualTarget(_ fan: Int) -> Double?
    func hold(_ fan: Int, at rpm: Double) -> Bool
    /// True only once the fan is confirmed to be back under macOS's control.
    func release(_ fan: Int) -> Bool
    /// Hottest chip temperature in °C, or nil if unreadable.
    func temperature() -> Double?
    /// macOS itself says the Mac is too hot.
    func underThermalPressure() -> Bool
}

/// Fans through the SMC. Reading works for any user; `hold` and `release` need root.
public final class SMCFans: FanHardware {
    public init() {}

    /// Only Macs that take a speed directly, like the M5 generation: a lowercase `F0md` mode key and no
    /// `Ftst`. Others need an extra unlock that fights macOS's own thermal manager; it's untested here,
    /// so those Macs are read-only.
    public static func supportsControl() -> Bool {
        var bytes = [UInt8](repeating: 0, count: 32), size: UInt32 = 0, type: UInt32 = 0
        // "No such key" and not just any failure, which would look the same as an unlock being needed.
        guard pulse_smc_read("Ftst", &bytes, &size, &type) == PULSE_SMC_NOT_FOUND,
              let count = read("FNum")?.first, count > 0, count < 10 else { return false }
        return (0..<Int(count)).allSatisfy { read("F\($0)md")?.count == 1 && raw("F\($0)Tg")?.type == floatType }
    }

    public func fans() -> [FanReading]? {
        guard let count = Self.read("FNum")?.first, count > 0, count < 10 else { return nil }
        var result: [FanReading] = []
        for i in 0..<Int(count) {
            guard let rpm = Self.float("F\(i)Ac"), let low = Self.float("F\(i)Mn"), let high = Self.float("F\(i)Mx"),
                  low >= 0, high > low, high < 20_000 else { return nil }
            result.append(FanReading(id: i, rpm: max(rpm, 0), minimum: low, maximum: high))
        }
        return result
    }

    public func manualTarget(_ fan: Int) -> Double? {
        guard Self.read("F\(fan)md") == [1] else { return nil }
        return Self.float("F\(fan)Tg")
    }

    public func hold(_ fan: Int, at rpm: Double) -> Bool {
        guard Self.write("F\(fan)md", [1]) else { return false }
        return Self.write("F\(fan)Tg", withUnsafeBytes(of: Float(rpm)) { Array($0) })
    }

    public func release(_ fan: Int) -> Bool { Self.write("F\(fan)md", [0]) && Self.read("F\(fan)md") == [0] }

    public func temperature() -> Double? {
        let t = pulse_cpu_temperature_hottest()
        return t > 0 ? t : nil
    }

    public func underThermalPressure() -> Bool {
        [.serious, .critical].contains(ProcessInfo.processInfo.thermalState)
    }

    private static let floatType: UInt32 = 0x666C_7420   // "flt "

    private static func raw(_ key: String) -> (bytes: [UInt8], type: UInt32)? {
        var bytes = [UInt8](repeating: 0, count: 32), size: UInt32 = 0, type: UInt32 = 0
        guard pulse_smc_read(key, &bytes, &size, &type) == 0 else { return nil }
        return (Array(bytes.prefix(Int(size))), type)
    }

    private static func read(_ key: String) -> [UInt8]? { raw(key)?.bytes }

    /// Older Intel Macs store speeds as 14.2 fixed point ("fpe2"), everything since as a float ("flt ").
    private static func float(_ key: String) -> Double? {
        guard let (b, type) = raw(key) else { return nil }
        if type == floatType, b.count == 4 {
            let v = b.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
            return v.isFinite ? Double(v) : nil
        }
        if type == 0x6670_6532, b.count == 2 { return Double(UInt16(b[0]) << 8 | UInt16(b[1])) / 4 }
        return nil
    }

    private static func write(_ key: String, _ bytes: [UInt8]) -> Bool {
        pulse_smc_write(key, bytes, UInt32(bytes.count)) == 0
    }
}
