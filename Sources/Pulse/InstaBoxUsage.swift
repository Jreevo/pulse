import Foundation

/// Account totals only. "Machines" includes paused disks, and daily starts can reset at midnight.
struct InstaBoxReading: Decodable, Equatable {
    struct Org: Decodable, Equatable { let tier: String }
    struct Limits: Decodable, Equatable { let maxMachines: Int, maxSnapshots: Int? }
    struct Cost: Decodable, Equatable {
        struct Starts: Decodable, Equatable {
            struct Window: Decodable, Equatable {
                let window: String
                let used: Int, max: Int
                let calendar: Bool?
                var title: String {
                    switch window {
                    case "day": calendar == true ? "Today" : "Last 24 hours"
                    case "hour": "Last hour"
                    case "minute": "Last minute"
                    default: window.capitalized
                    }
                }
            }
            let windows: [Window]
            let nextStartUSD: Double?
        }

        let periodEnd: String?
        let running: Int
        let costUSD, allowanceUSD, creditRemainingUSD, overageUSD: Double?
        let includedDiskGiB: Int?
        let starts: Starts?
    }

    let org: Org
    let machines, snapshots, allocatedDiskGiB: Int
    let limits: Limits
    let cost: Cost

    var heading: String {
        let tier = org.tier.capitalized
        guard let end = cost.periodEnd, let date = ISO8601DateFormatter().date(from: end) else { return tier }
        // The period ends at an exclusive UTC boundary. Avoid promising a renewal.
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "MMM d"
        return "\(tier) · Through \(formatter.string(from: date.addingTimeInterval(-1)))"
    }

    var summary: String {
        let saved = limits.maxSnapshots.flatMap { $0 > 0 ? "\(snapshots) of \($0) snapshots" : nil }
        return "\(cost.running) running · " + (saved ?? "\(snapshots) snapshot\(snapshots == 1 ? "" : "s")")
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
    nonisolated static let tool = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/instabox").path

    func panelOpened() {
        installed = FileManager.default.isExecutableFile(atPath: Self.tool)
        guard installed, polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                let result = await Task.detached(priority: .utility) {
                    Self.result(CommandOutput.of(Self.tool, ["usage", "--json"],
                                                 environment: ["INSTABOX_NO_TELEMETRY": "1"], timeout: 10))
                }.value
                guard !Task.isCancelled, let self else { return }
                switch result {
                case .success(let latest): reading = latest; problem = nil; live = true
                case .failure(let why):
                    if why == .signedOut { reading = nil }
                    problem = why; live = false
                }
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    func panelClosed() {
        polling?.cancel()
        polling = nil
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
