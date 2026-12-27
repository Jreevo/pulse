import Foundation

/// Account totals only. "Machines" includes paused disks, and daily starts can reset at midnight.
struct InstaBoxReading: Decodable, Equatable {
    struct Org: Decodable, Equatable { let tier: String }
    struct Limits: Decodable, Equatable {
        let maxMachines: Int, maxSnapshots: Int?, maxStoredGiB: Int?
        let unlimited: [String]?
        func capped(_ key: String, _ value: Int?) -> Int? {
            value == 0 && unlimited?.contains(key) == true ? nil : value
        }
    }
    struct Cost: Decodable, Equatable {
        struct Starts: Decodable, Equatable {
            struct Window: Decodable, Equatable {
                let window: String
                let used: Int, max: Int?, included: Int?
                var allowance: Int? { included ?? max }
                let calendar: Bool?
                var title: String {
                    switch window {
                    case "day": calendar == true ? "Today (UTC)" : "Last 24 hours"
                    case "hour": "Last hour"
                    case "minute": "Last minute"
                    default: window.capitalized
                    }
                }
            }
            let windows: [Window]?
            let nextStartUSD: Double?
            let enforced: Bool?, extraStarts: String?, extraMonth: Int?
            let nextStartBlocked: Bool?
            var blocked: Bool {
                guard enforced != false else { return false }
                return nextStartBlocked == true || (windows ?? []).contains { w in
                    if let max = w.max, w.used >= max { return true }
                    return extraStarts == "fail" && w.included.map { w.used >= $0 } == true
                }
            }
        }

        let periodEnd: String?
        let running: Int?
        let costUSD, allowanceUSD, creditRemainingUSD, overageUSD: Double?
        let includedDiskGiB: Int?
        let starts: Starts?
    }

    let org: Org?
    let machines, snapshots: Int, allocatedDiskGiB: Int?
    let limits: Limits
    let cost: Cost?

    static func money(_ amount: Double) -> String {
        amount > 0 && amount < 0.01 ? "<$0.01" : BoatReading.dollars(amount)
    }

    var storageLimit: Int? { limits.capped("maxStoredGiB", limits.maxStoredGiB) }
    var includedDisk: Int? { cost?.includedDiskGiB.flatMap { $0 > 0 ? $0 : nil } }
    var machineLimit: Int? { limits.capped("maxMachines", limits.maxMachines) }

    var heading: String {
        let tier = org?.tier.capitalized ?? "Account"
        guard let end = cost?.periodEnd else { return tier }
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = ISO8601DateFormatter().date(from: end) ?? precise.date(from: end) else { return tier }
        // The period ends at an exclusive UTC boundary. Avoid promising a renewal.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "MMM d"
        return "\(tier) · Through \(formatter.string(from: date.addingTimeInterval(-1)))"
    }

    var summary: String {
        let saved = limits.capped("maxSnapshots", limits.maxSnapshots)
            .map { "\(snapshots) of \($0) snapshots" } ?? "\(snapshots) snapshot\(snapshots == 1 ? "" : "s")"
        return [cost?.running.map { "\($0) running" }, saved].compactMap { $0 }.joined(separator: " · ")
    }
}

@MainActor
final class InstaBoxAccount: ObservableObject {
    enum Problem: Error, Equatable {
        case signedOut, unreachable, unreadable
        var text: String {
            switch self {
            case .signedOut: "InstaBox sign-in or access required."
            case .unreachable: "Can't reach InstaBox right now."
            case .unreadable: "Couldn't read InstaBox usage."
            }
        }
    }

    @Published private(set) var installed = false
    @Published private(set) var reading: InstaBoxReading?
    @Published private(set) var problem: Problem?
    @Published private(set) var live = false
    private var polling: Task<Void, Never>?
    private var panelOpen = false
    private var checking = false
    private var session = UUID()
    nonisolated static let tool = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/instabox").path

    func panelOpened() {
        panelOpen = true
        installed = FileManager.default.isExecutableFile(atPath: Self.tool)
        check()
    }

    private func check() {
        guard panelOpen, installed, !checking else { return }
        checking = true
        let requested = session
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                Self.result(CommandOutput.of(Self.tool, ["usage", "--json"],
                                             environment: ["INSTABOX_NO_TELEMETRY": "1"], timeout: 10))
            }.value
            guard let self else { return }
            checking = false
            guard panelOpen, installed else { return }
            guard requested == session else { check(); return }
            switch result {
            case .success(let latest): reading = latest; problem = nil; live = true
            case .failure(let why): reading = nil; problem = why; live = false
            }
            polling = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                self?.check()
            }
        }
    }

    func panelClosed() {
        panelOpen = false
        session = UUID()
        polling?.cancel()
        polling = nil
        reading = nil
        problem = nil
        live = false
    }

    nonisolated static func result(_ output: CommandOutput?) -> Result<InstaBoxReading, Problem> {
        guard let output else { return .failure(.unreachable) }
        guard output.status == 0 else { return .failure(output.status == 3 ? .signedOut : .unreachable) }
        guard let reading = try? JSONDecoder().decode(InstaBoxReading.self, from: output.data) else {
            return .failure(.unreadable)
        }
        return .success(reading)
    }
}
