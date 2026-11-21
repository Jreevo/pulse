import Foundation
import UserNotifications

/// Sends a notification when something stays bad, with a cooldown so it never nags.
final class AlertManager {
    private let monitor: SystemMonitor
    private let prefs = Prefs.shared
    private var cpuHighSince: Date?
    private var tempHighSince: Date?
    private var lastFired: [String: Date] = [:]
    private let cooldown: TimeInterval = 15 * 60
    private var authorized = false
    /// Sampled only while CPU is high, so the alert can name the culprit.
    private let processSensor = ProcessSensor()
    private var latestProcesses: [ProcessGroup] = []

    init(monitor: SystemMonitor) {
        self.monitor = monitor
        requestAuthorizationIfNeeded()
    }

    func requestAuthorizationIfNeeded() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async { self.authorized = granted }
        }
    }

    func evaluate() {
        let now = Date()

        // CPU: sustained above threshold.
        if prefs.cpuAlert, monitor.cpu.total * 100 >= prefs.cpuThreshold {
            if cpuHighSince == nil { cpuHighSince = now; processSensor.reset() }
            processSensor.sample { [weak self] in self?.latestProcesses = $0 }
            if now.timeIntervalSince(cpuHighSince!) >= prefs.cpuMinutes * 60 {
                let top = latestProcesses.max(by: { $0.cpu < $1.cpu })?.name
                fire("cpu", title: "CPU has been above \(Int(prefs.cpuThreshold))% for \(Self.minutes(prefs.cpuMinutes))",
                     body: top.map { "Top app right now: \($0)." } ?? "Open Pulse to see what's using it.")
            }
        } else if cpuHighSince != nil { cpuHighSince = nil; latestProcesses = []; processSensor.reset() }

        // Memory pressure: macOS's own "running out of memory" signal.
        if prefs.memoryAlert, monitor.memory.pressure != .normal {
            let critical = monitor.memory.pressure == .critical
            fire("mem", title: critical ? "Memory is critically low" : "Memory is running low",
                 body: "Quitting unused apps will speed your Mac back up.")
        }

        // Disk space.
        let freeGB = Double(monitor.disk.available) / 1_000_000_000
        if prefs.diskAlert, monitor.disk.total > 0, freeGB < prefs.diskThresholdGB {
            fire("disk", title: "Startup disk is almost full",
                 body: String(format: "Only %.1f GB free.", freeGB))
        }

        // Temperature: sustained for a minute so short spikes don't count.
        if prefs.tempAlert, let t = monitor.temperature, t >= prefs.tempThreshold {
            tempHighSince = tempHighSince ?? now
            if now.timeIntervalSince(tempHighSince!) >= 60 {
                fire("temp", title: "Your Mac is running hot", body: String(format: "Chip temperature is %.0f°C.", t))
            }
        } else { tempHighSince = nil }
    }

    func sendTest() {
        post(title: "Pulse alerts are on", body: "You'll get a heads-up like this when your Mac is under strain.")
    }

    private func fire(_ key: String, title: String, body: String) {
        if let last = lastFired[key], Date().timeIntervalSince(last) < cooldown { return }
        lastFired[key] = Date()
        post(title: title, body: body)
    }

    private func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    private static func minutes(_ m: Double) -> String { m == 1 ? "1 minute" : "\(Int(m)) minutes" }
}
