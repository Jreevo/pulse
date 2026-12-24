import Foundation

/// What a boat.dev account has used of its plan.
struct BoatReading: Equatable {
    struct Meter: Equatable {
        var used: Int, limit: Int
        var fraction: Double { limit > 0 ? min(max(Double(used) / Double(limit), 0), 1) : 0 }
    }

    /// Machine time, in seconds. Bigger machines use it up faster, so it's shown as money.
    var planSeconds: Double
    var secondsLeft: Double
    var lastDaySeconds: Double
    var secondsPerDollar: Double
    var walletDollars: Double
    var periodEnd: Date?
    /// Cancelled: the plan stops at `periodEnd` instead of renewing.
    var ending: Bool
    var canStart: Bool
    var day: Meter
    var hour: Meter
    var minute: Meter
    var machines: Meter
    /// Nil if Boat didn't say; the rest is still worth showing.
    var snapshots: Meter?
    var extraSnapshotDollars: Double?
    var checked: Date

    var fractionUsed: Double { planSeconds > 0 ? min(max(1 - secondsLeft / planSeconds, 0), 1) : 0 }
    var dollarsUsed: Double { max(0, planSeconds - secondsLeft) / secondsPerDollar }
    var planDollars: Double { planSeconds / secondsPerDollar }

    /// Assumes every day until renewal is like the last 24 hours. Boat's website shows its own estimate,
    /// which its tool doesn't report, so the two can differ.
    var forecast: String? {
        guard planSeconds > 0 else { return nil }
        if secondsLeft <= 0 { return "Plan used up. More comes out of your Boat wallet (\(Self.dollars(walletDollars)))." }
        guard let periodEnd, periodEnd > checked else { return nil }
        let left = secondsLeft - lastDaySeconds * periodEnd.timeIntervalSince(checked) / 86_400
        if left >= 0 { return "At this pace, about \(Self.dollars((left / secondsPerDollar).rounded(.down))) left at \(ending ? "the end" : "renewal")" }
        let out = checked.addingTimeInterval(secondsLeft / lastDaySeconds * 86_400)
        return "At this pace, the plan runs out around \(Self.day(out))"
    }

    static func dollars(_ value: Double) -> String {
        value == value.rounded() ? String(format: "$%.0f", value) : String(format: "$%.2f", value)
    }

    static func day(_ date: Date) -> String { date.formatted(.dateTime.month(.abbreviated).day()) }

    /// From the output of `boat limits` and `boat snapshots`. Nil if the first isn't what Pulse expects.
    init?(limits: Data, snapshots saved: Data?, now: Date = Date()) {
        let decoder = JSONDecoder()
        guard let l = try? decoder.decode(Limits.self, from: limits) else { return nil }
        planSeconds = l.subscriptionQuotaSeconds ?? 0
        secondsLeft = max(0, l.subscriptionRemainingSeconds ?? 0)
        lastDaySeconds = max(0, l.last24hUsageSeconds ?? 0)
        secondsPerDollar = l.creditSecondsPerDollar.flatMap { $0 > 0 ? $0 : nil } ?? 100_000
        walletDollars = l.wallet?.balanceDollars ?? 0
        periodEnd = Self.date(l.subscriptionCurrentPeriodEnd)
        ending = l.subscriptionCancelAtPeriodEnd ?? false
        canStart = l.canStart ?? true
        day = l.starts.day.meter
        hour = l.starts.hour.meter
        minute = l.starts.minute.meter
        machines = Meter(used: l.activeSandboxes, limit: l.maxActiveSandboxes)
        let allowance = saved.flatMap { try? decoder.decode(Saved.self, from: $0) }?.savedAllowance
        snapshots = allowance.map { Meter(used: $0.used, limit: $0.included) }
        extraSnapshotDollars = allowance?.pricePerExtraDailyDollars
        checked = now
    }

    private static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = format.date(from: text) { return date }
        format.formatOptions = [.withInternetDateTime]
        return format.date(from: text)
    }

    private struct Limits: Decodable {
        struct Starts: Decodable {
            struct Window: Decodable {
                var used: Int, limit: Int
                var meter: Meter { Meter(used: used, limit: limit) }
            }
            var day: Window, hour: Window, minute: Window
        }
        struct Wallet: Decodable { var balanceDollars: Double? }
        var starts: Starts
        var activeSandboxes: Int, maxActiveSandboxes: Int
        var wallet: Wallet?
        var canStart: Bool?
        var creditSecondsPerDollar: Double?
        var last24hUsageSeconds: Double?
        var subscriptionQuotaSeconds: Double?
        var subscriptionRemainingSeconds: Double?
        var subscriptionCurrentPeriodEnd: String?
        var subscriptionCancelAtPeriodEnd: Bool?
    }

    private struct Saved: Decodable {
        struct Allowance: Decodable { var used: Int, included: Int, pricePerExtraDailyDollars: Double? }
        var savedAllowance: Allowance
    }
}

/// Reads boat.dev through its own command line tool, which holds the sign-in; Pulse never sees a password or key.
/// Only while the panel is open, and only commands that look, never ones that change anything.
@MainActor
final class BoatAccount: ObservableObject {
    enum Problem: Error, Equatable {
        case signedOut, unreachable, unreadable
        var text: String {
            switch self {
            case .signedOut: "Signed out. Run \"boat login\" in Terminal."
            case .unreachable: "Can't reach Boat right now."
            case .unreadable: "Couldn't read Boat's answer. Pulse may need an update."
            }
        }
    }

    /// False on Macs without Boat, where the card stays hidden.
    @Published private(set) var installed = false
    @Published private(set) var reading: BoatReading?
    @Published private(set) var problem: Problem?
    /// False while showing numbers from the last time the panel was open.
    @Published private(set) var live = false

    private var panelOpen = false
    private var checking = false
    private var next: DispatchWorkItem?

    /// Only this place, so an unrelated program called "boat" is never run.
    nonisolated private static let tool = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ascii/bin/boat").path

    func panelOpened() {
        panelOpen = true
        let found = FileManager.default.isExecutableFile(atPath: Self.tool)
        if found != installed { installed = found }
        check()
    }

    func panelClosed() {
        panelOpen = false
        next?.cancel()
        if live { live = false }
    }

    private func check() {
        next?.cancel()
        guard installed, panelOpen, !checking else { return }
        checking = true
        Task { [weak self] in
            async let limits = Self.ask(["limits"])
            async let snapshots = Self.ask(["snapshots", "--limit", "1"])   // only the totals matter
            let result = Self.result(await limits, await snapshots)
            guard let self else { return }
            checking = false
            switch result {
            case .success(let new): reading = new; problem = nil; live = panelOpen
            case .failure(let why): problem = why; live = false
            }
            guard panelOpen else { return }
            let work = DispatchWorkItem { [weak self] in self?.check() }
            next = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: work)
        }
    }

    nonisolated private static func ask(_ arguments: [String]) async -> CommandOutput? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async {
                done.resume(returning: CommandOutput.of(tool, arguments + ["--json", "--no-update"], timeout: 10))
            }
        }
    }

    nonisolated static func result(_ limits: CommandOutput?, _ snapshots: CommandOutput?) -> Result<BoatReading, Problem> {
        guard let limits else { return .failure(.unreachable) }
        guard limits.status == 0 else {
            struct Failure: Decodable { var code: String? }
            let code = (try? JSONDecoder().decode(Failure.self, from: limits.data))?.code
            return .failure(code == "unauthorized" ? .signedOut : .unreachable)
        }
        let saved = snapshots?.status == 0 ? snapshots?.data : nil
        return BoatReading(limits: limits.data, snapshots: saved).map(Result.success) ?? .failure(.unreadable)
    }
}

/// Runs a command line tool to the end and collects what it prints. Blocks, so not on the main thread.
struct CommandOutput {
    var status: Int32
    var data: Data

    /// Nil if it couldn't start.
    static func of(_ tool: String, _ arguments: [String], environment: [String: String] = [:], timeout: Double) -> CommandOutput? {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        // Killing it also closes the pipe, which ends the read below.
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CommandOutput(status: process.terminationStatus, data: data)
    }
}
