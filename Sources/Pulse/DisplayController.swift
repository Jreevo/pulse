import AppKit
import os

/// A monitor Pulse switched off. Persisted so it can be recovered after a crash.
struct OffRecord: Codable, Equatable {
    var id: UInt32
    var vendor: UInt32
    var model: UInt32
    var serial: UInt32
    var name: String
    /// Another monitor reporting the same hardware was connected. Nil in records from Monitor Switch.
    var hasTwin: Bool?
    /// macOS reuses display IDs for different monitors, so the hardware is part of the identity.
    var key: String { "\(hardware)-\(id)" }
    var hardware: String { "\(vendor)-\(model)-\(serial)" }

    /// A monitor can come back under a new ID, but identical twins can only be told apart by ID.
    func matches(id other: UInt32, hardware otherHardware: String) -> Bool {
        guard hardware == otherHardware else { return false }
        return other == id || hasTwin == false || (hasTwin == nil && serial != 0)
    }
}

struct ExternalMonitor: Equatable, Identifiable {
    var id: String         // OffRecord.key
    var display: UInt32    // only meaningful while it's on
    var name: String
    var isOn: Bool
}

enum DisplayError: LocalizedError {
    case unsupported
    case lastScreen
    case system(Int32)

    var errorDescription: String? {
        switch self {
        case .unsupported: return "This version of macOS doesn't allow monitors to be switched off this way."
        case .lastScreen: return "That would leave you with no working screen, so nothing was changed."
        case .system(let code): return "macOS refused the change (error \(code))."
        }
    }
}

/// Connects and disconnects external displays in software. macOS has no public API
/// for this, so it uses SkyLight's SLSConfigureDisplayEnabled, looked up at runtime.
final class DisplayController {
    private typealias ListFn = @convention(c) (UInt32, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>) -> Int32
    private typealias EnableFn = @convention(c) (CGDisplayConfigRef?, UInt32, Bool) -> Int32

    private let listFn: ListFn?
    private let enableFn: EnableFn?
    private let defaults: UserDefaults
    private let key = "offMonitors"
    private let log = Logger(subsystem: "com.cernvo.pulse", category: "displays")
    /// Starts at launch: Pulse may have been restarted right after switching a monitor.
    private var lastChange = Date()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
        listFn = dlsym(lib, "SLSGetDisplayList").map { unsafeBitCast($0, to: ListFn.self) }
        enableFn = dlsym(lib, "SLSConfigureDisplayEnabled").map { unsafeBitCast($0, to: EnableFn.self) }
    }

    private(set) var offRecords: [OffRecord] {
        get { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([OffRecord].self, from: $0) } ?? [] }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }

    func onlineIDs() -> [UInt32] {
        var ids = [UInt32](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// Not even a sleeping one. Sleeping screens come back by themselves.
    var hasNoScreen: Bool { !onlineIDs().contains { CGDisplayIsActive($0) != 0 || CGDisplayIsAsleep($0) != 0 } }

    func canTurnOff(_ ids: [UInt32]) -> Bool { Self.leavesAScreen(usable: usableIDs(), turningOff: ids) }

    func usableIDs() -> [UInt32] {
        onlineIDs().filter { CGDisplayIsActive($0) != 0 && CGDisplayIsAsleep($0) == 0 }
    }

    /// External monitors, on and off, in a stable order.
    func monitors() -> [ExternalMonitor] {
        reconcile()
        let on = onlineIDs().filter { CGDisplayIsBuiltin($0) == 0 }.map { ExternalMonitor(id: Self.record(of: $0).key, display: $0, name: Self.name(of: $0), isOn: true) }
        let online = onlineIDs()
        let off = offRecords.filter { r in !online.contains { Self.matches(r, $0) } }.map { ExternalMonitor(id: $0.key, display: $0.id, name: $0.name, isOn: false) }
        return Self.numbered((on + off).sorted { ($0.name, $0.id) < ($1.name, $1.id) })
    }

    /// Two of the same model would otherwise look identical: "LG", "LG" becomes "LG (1)", "LG (2)".
    static func numbered(_ monitors: [ExternalMonitor]) -> [ExternalMonitor] {
        let sameName = Dictionary(grouping: monitors, by: \.name)
        return monitors.map { monitor in
            guard let twins = sameName[monitor.name], twins.count > 1, let i = twins.firstIndex(of: monitor) else { return monitor }
            var result = monitor
            result.name += " (\(i + 1))"
            return result
        }
    }

    /// Refuses any change that would leave no usable screen.
    static func leavesAScreen(usable: [UInt32], turningOff: [UInt32]) -> Bool {
        !Set(usable).subtracting(turningOff).isEmpty
    }

    func turnOff(_ ids: [UInt32]) throws {
        let targets = ids.filter { onlineIDs().contains($0) && CGDisplayIsBuiltin($0) == 0 }
        guard !targets.isEmpty else { return }
        guard canTurnOff(targets) else { throw DisplayError.lastScreen }
        // Saved first, so a crash midway can't lose track of a dark monitor.
        offRecords = offRecords.filter { r in !targets.contains { Self.matches(r, $0) } } + targets.map { id in
            var record = Self.record(of: id)
            record.hasTwin = onlineIDs().contains { $0 != id && Self.record(of: $0).hardware == record.hardware }
            return record
        }
        try setEnabled(false, targets)
    }

    /// Records are only cleared once the monitor is really back (see `reconcile`).
    func turnOn(_ keys: [String]) throws {
        let targets = offRecords.filter { keys.contains($0.key) }.compactMap(currentID)
        guard !targets.isEmpty else { return }
        try setEnabled(true, targets)
    }

    func forget(_ key: String) { offRecords.removeAll { $0.key == key } }

    private static func record(of id: UInt32) -> OffRecord {
        OffRecord(id: id, vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id),
                  serial: CGDisplaySerialNumber(id), name: name(of: id))
    }

    /// Drops records for monitors that are back, e.g. after a replug or restart.
    /// A monitor can briefly report itself online while going off, so records are kept
    /// until things have been quiet for a while; losing one would strand a dark monitor.
    func reconcile() {
        guard Date().timeIntervalSince(lastChange) > 10 else { return }
        let records = offRecords
        let online = onlineIDs()
        let remaining = records.filter { record in !online.contains { Self.matches(record, $0) } }
        if remaining != records { offRecords = remaining }
    }

    /// Display IDs can change across restarts, so fall back to the hardware identity.
    /// Nil if macOS knows no such monitor now; the old ID could belong to a different one.
    private func currentID(for record: OffRecord) -> UInt32? {
        let saved = Self.matches(record, record.id) ? record.id : nil
        guard let listFn else { return saved }
        var ids = [UInt32](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard listFn(32, &ids, &count) == 0 else { return saved }
        let known = ids.prefix(Int(count))
        if known.contains(where: { $0 == record.id && Self.matches(record, $0) }) { return record.id }
        return known.first { Self.matches(record, $0) }
    }

    private static func matches(_ r: OffRecord, _ id: UInt32) -> Bool {
        r.matches(id: id, hardware: record(of: id).hardware)
    }

    /// One display at a time, each confirmed before the next. Given several at once, or
    /// a second change while the first is settling, macOS reports success but doesn't
    /// apply it, so the online list is the only reliable answer.
    private func setEnabled(_ enabled: Bool, _ ids: [UInt32]) throws {
        guard let enableFn else { throw DisplayError.unsupported }
        var failure: DisplayError?
        lastChange = Date()
        defer { lastChange = Date() }
        for id in ids {
            var code: Int32 = 0
            for _ in 0..<6 where onlineIDs().contains(id) != enabled {
                // Checked every time: the lid may have closed or a cable come out since the last one.
                if !enabled, !canTurnOff(ids) { throw DisplayError.lastScreen }
                code = commit(enableFn, id, enabled)
                let deadline = Date().addingTimeInterval(1)
                while onlineIDs().contains(id) != enabled, Date() < deadline { usleep(50_000) }
                log.notice("set \(id) on=\(enabled) code=\(code) online=\(self.onlineIDs())")
            }
            // Keep going, so one stubborn monitor can't leave another dark.
            if onlineIDs().contains(id) != enabled { failure = failure ?? .system(code) }
        }
        if let failure { throw failure }
    }

    private func commit(_ enableFn: EnableFn, _ id: UInt32, _ enabled: Bool) -> Int32 {
        var config: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&config).rawValue
        guard begin == 0 else { return begin }
        let result = enableFn(config, id, enabled)
        guard result == 0 else { CGCancelDisplayConfiguration(config); return result }
        return CGCompleteDisplayConfiguration(config, .forSession).rawValue
    }

    private static func name(of id: UInt32) -> String {
        let numberKey = NSDeviceDescriptionKey("NSScreenNumber")
        return NSScreen.screens.first { ($0.deviceDescription[numberKey] as? NSNumber)?.uint32Value == id }?
            .localizedName ?? "Monitor \(id)"
    }
}
