import Foundation
import Combine

// MARK: - Preferences

enum MenuBarStyle: String, CaseIterable, Identifiable {
    case graphs, numbers, ring
    var id: String { rawValue }
    var title: String {
        switch self {
        case .graphs: "Mini graphs"
        case .numbers: "Numbers"
        case .ring: "Single icon"
        }
    }
}

enum ProcessSort: String { case cpu, memory }

final class Prefs: ObservableObject {
    static let shared = Prefs()
    private let d = UserDefaults.standard

    @Published var style: MenuBarStyle { didSet { d.set(style.rawValue, forKey: "style") } }
    @Published var showCPU: Bool { didSet { d.set(showCPU, forKey: "showCPU") } }
    @Published var showRAM: Bool { didSet { d.set(showRAM, forKey: "showRAM") } }
    @Published var showNet: Bool { didSet { d.set(showNet, forKey: "showNet") } }
    @Published var refreshSeconds: Double { didSet { d.set(refreshSeconds, forKey: "refreshSeconds") } }
    @Published var processSort: ProcessSort { didSet { d.set(processSort.rawValue, forKey: "processSort") } }

    @Published var cpuAlert: Bool { didSet { d.set(cpuAlert, forKey: "cpuAlert") } }
    @Published var cpuThreshold: Double { didSet { d.set(cpuThreshold, forKey: "cpuThreshold") } }
    @Published var cpuMinutes: Double { didSet { d.set(cpuMinutes, forKey: "cpuMinutes") } }
    @Published var memoryAlert: Bool { didSet { d.set(memoryAlert, forKey: "memoryAlert") } }
    @Published var diskAlert: Bool { didSet { d.set(diskAlert, forKey: "diskAlert") } }
    @Published var diskThresholdGB: Double { didSet { d.set(diskThresholdGB, forKey: "diskThresholdGB") } }
    @Published var tempAlert: Bool { didSet { d.set(tempAlert, forKey: "tempAlert") } }
    @Published var tempThreshold: Double { didSet { d.set(tempThreshold, forKey: "tempThreshold") } }

    private init() {
        d.register(defaults: [
            "style": MenuBarStyle.graphs.rawValue,
            "showCPU": true, "showRAM": true, "showNet": true,
            "refreshSeconds": 2.0, "processSort": ProcessSort.cpu.rawValue,
            "cpuAlert": true, "cpuThreshold": 90.0, "cpuMinutes": 1.0,
            "memoryAlert": true,
            "diskAlert": true, "diskThresholdGB": 10.0,
            "tempAlert": false, "tempThreshold": 95.0,
        ])
        style = MenuBarStyle(rawValue: d.string(forKey: "style") ?? "") ?? .graphs
        showCPU = d.bool(forKey: "showCPU")
        showRAM = d.bool(forKey: "showRAM")
        showNet = d.bool(forKey: "showNet")
        refreshSeconds = d.double(forKey: "refreshSeconds")
        processSort = ProcessSort(rawValue: d.string(forKey: "processSort") ?? "") ?? .cpu
        cpuAlert = d.bool(forKey: "cpuAlert")
        cpuThreshold = d.double(forKey: "cpuThreshold")
        cpuMinutes = d.double(forKey: "cpuMinutes")
        memoryAlert = d.bool(forKey: "memoryAlert")
        diskAlert = d.bool(forKey: "diskAlert")
        diskThresholdGB = d.double(forKey: "diskThresholdGB")
        tempAlert = d.bool(forKey: "tempAlert")
        tempThreshold = d.double(forKey: "tempThreshold")
    }
}

// MARK: - Monitor

/// Fixed-length rolling history for graphs.
struct History {
    private(set) var values: [Double]
    init(count: Int) { values = Array(repeating: 0, count: count) }
    mutating func push(_ v: Double) { values.removeFirst(); values.append(v) }
}

final class SystemMonitor: ObservableObject {
    static let historyLength = 60

    private(set) var cpu = CPUReading()
    private(set) var memory = MemoryReading()
    private(set) var network = NetworkReading()
    private(set) var disk = DiskReading()
    private(set) var battery = BatteryReading()
    private(set) var temperature: Double?
    private(set) var processes: [ProcessGroup] = [] { willSet { objectWillChange.send() } }
    private(set) var cpuHistory = History(count: historyLength)
    private(set) var memHistory = History(count: historyLength)
    private(set) var downHistory = History(count: historyLength)
    private(set) var upHistory = History(count: historyLength)
    private(set) var todayDown: UInt64 = 0
    private(set) var todayUp: UInt64 = 0

    var panelVisible = false {
        didSet {
            guard panelVisible != oldValue else { return }
            if panelVisible {
                objectWillChange.send()
                battery = batterySensor.read()
                temperature = tempSensor.read(force: true)
            } else {
                topAppsVisible = false
            }
        }
    }

    // Process scans are expensive. Warm up a fresh pair of samples only on This Mac.
    private var processSession = 0
    var topAppsVisible = false {
        didSet {
            guard topAppsVisible != oldValue else { return }
            processSession += 1
            guard topAppsVisible, panelVisible else { processes = []; return }
            processSensor.reset()
            processSensor.sample { _ in }
            let session = processSession
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, session == self.processSession else { return }
                self.refreshProcesses()
            }
        }
    }

    let tick = PassthroughSubject<Void, Never>()

    private let cpuSensor = CPUSensor()
    private let memSensor = MemorySensor()
    private let netSensor = NetworkSensor()
    private let diskSensor = DiskSensor()
    private let batterySensor = BatterySensor()
    private let tempSensor = TemperatureSensor()
    private let processSensor = ProcessSensor()
    private var timer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var dayKey: String
    private var lastSave = Date()

    init() {
        let d = UserDefaults.standard
        dayKey = Self.todayKey()
        if d.string(forKey: "netDay") == dayKey {
            todayDown = UInt64(d.double(forKey: "netDown"))
            todayUp = UInt64(d.double(forKey: "netUp"))
        }
        // Rate-based sensors need a baseline; take the first real sample after a short gap
        // so a near-zero interval can't produce a huge fake spike in the graphs.
        _ = cpuSensor.read(); _ = netSensor.read(); _ = diskSensor.read()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.sample() }
        Prefs.shared.$refreshSeconds.removeDuplicates().sink { [weak self] s in self?.startTimer(s) }.store(in: &cancellables)
    }

    private func startTimer(_ seconds: Double) {
        timer?.invalidate()
        let t = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in self?.sample() }
        t.tolerance = seconds * 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func refreshProcesses() {
        guard panelVisible, topAppsVisible else { return }
        let session = processSession
        processSensor.sample { [weak self] groups in
            guard let self, self.processSession == session else { return }
            self.processes = groups
        }
    }

    // Properties aren't @Published: that would send ~13 change notifications per tick (one per field).
    // A single notification up front lets any open view redraw once.
    private func sample() {
        objectWillChange.send()
        cpu = Prof.t("cpu") { cpuSensor.read() }
        memory = Prof.t("mem") { memSensor.read() }
        network = Prof.t("net") { netSensor.read() }
        disk = Prof.t("disk") { diskSensor.read() }
        if panelVisible {
            battery = Prof.t("battery") { batterySensor.read() }
        }
        if panelVisible || Prefs.shared.tempAlert {
            temperature = Prof.t("temp") { tempSensor.read() }
        }
        refreshProcesses()

        cpuHistory.push(cpu.total)
        memHistory.push(memory.fraction)
        downHistory.push(network.downPerSec)
        upHistory.push(network.upPerSec)

        let key = Self.todayKey()
        if key != dayKey { dayKey = key; todayDown = 0; todayUp = 0 }
        todayDown &+= network.downDelta
        todayUp &+= network.upDelta
        if Date().timeIntervalSince(lastSave) > 30 { saveTotals() }

        Prof.t("tick-subscribers") { tick.send() }
        Prof.tick()
    }

    func saveTotals() {
        lastSave = Date()
        let d = UserDefaults.standard
        d.set(dayKey, forKey: "netDay")
        d.set(Double(todayDown), forKey: "netDown")
        d.set(Double(todayUp), forKey: "netUp")
    }

    private static func todayKey() -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return "\(c.year!)-\(c.month!)-\(c.day!)"
    }
}

extension SystemMonitor {
    /// What the menu bar shows, reduced to what each style actually draws (and rounded to what's visible)
    /// so that ticks with no visible change compare equal and skip redrawing.
    func menuBarContent(prefs: Prefs, isDark: Bool) -> MenuBarContent {
        func r(_ v: Double) -> Double { (v * 100).rounded() / 100 }
        func rate(_ v: Double) -> Double { (v / 1000).rounded() * 1000 }
        var c = MenuBarContent(
            style: prefs.style, showCPU: prefs.showCPU, showRAM: prefs.showRAM, showNet: prefs.showNet,
            cpu: r(cpu.total), cpuHistory: [], memory: r(memory.fraction), pressure: memory.pressure,
            down: rate(network.downPerSec), up: rate(network.upPerSec), downHistory: [], upHistory: [],
            isDark: isDark
        )
        switch prefs.style {
        case .graphs:
            c.cpuHistory = cpuHistory.values
            c.downHistory = downHistory.values
            c.upHistory = upHistory.values
        case .ring:
            c.memory = 0; c.down = 0; c.up = 0
        case .numbers:
            break
        }
        return c
    }
}

// MARK: - Formatting

enum Fmt {
    static func bytes(_ b: Double, decimals: Int = 1) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = b, i = 0
        while v >= 1000 && i < units.count - 1 { v /= 1000; i += 1 }
        return i == 0 ? "\(Int(v)) B" : String(format: "%.\(v >= 100 ? 0 : decimals)f %@", v, units[i])
    }
    static func bytes(_ b: UInt64) -> String { bytes(Double(b)) }
    static func gb(_ b: UInt64) -> String { String(format: "%.1f", Double(b) / 1_073_741_824) }
    static func rate(_ bps: Double) -> String { bytes(bps) + "/s" }

    /// Compact form for the menu bar: "1.2M", "84K", "0K".
    static func compactRate(_ bps: Double) -> String {
        if bps >= 1_000_000_000 { return String(format: "%.1fG", bps / 1_000_000_000) }
        if bps >= 10_000_000 { return String(format: "%.0fM", bps / 1_000_000) }
        if bps >= 1_000_000 { return String(format: "%.1fM", bps / 1_000_000) }
        return String(format: "%.0fK", bps / 1000)
    }
    static func pct(_ f: Double) -> String { "\(Int((f * 100).rounded()))%" }

    static func duration(_ seconds: TimeInterval) -> String {
        let m = Int(seconds) / 60, h = m / 60, d = h / 24
        if d > 0 { return "\(d)d \(h % 24)h" }
        if h > 0 { return "\(h)h \(m % 60)m" }
        return "\(m)m"
    }
}
