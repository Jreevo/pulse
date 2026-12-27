import SwiftUI
import PulseFanCore

/// Fan speeds, and who sets them. Hidden on Macs without fans.
struct FansCard: View {
    @ObservedObject var fans: FanController

    var body: some View {
        if !fans.fans.isEmpty {
            Card {
                HStack {
                    Title("Fans", color: Palette.fans)
                    Spacer()
                    Sub(fans.readable ? fans.fans.map { Int($0.rpm.rounded()).formatted() }.joined(separator: " · ") + " rpm" : "Can't read speed")
                }
                if fans.canControl {
                    Picker("Fan speed", selection: Binding(get: { fans.mode }, set: { fans.choose($0) })) {
                        Text("Automatic").tag(FanMode.automatic)
                        Text("Custom").tag(FanMode.custom)
                        Text("Full speed").tag(FanMode.full)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .labelsHidden()
                    if fans.mode == .custom { slider }
                    if let note = fans.note {
                        Note(note)
                    } else if !fans.helperInstalled {
                        Note("Changing the speed asks for your Mac password the first time.")
                    }
                    if fans.otherFanApp {
                        Note("Macs Fan Control is also open. Use only one of them to change the fans.")
                    }
                } else {
                    Note("Pulse can show the fans on this Mac but not change them.")
                }
            }
        }
    }

    private var slider: some View {
        HStack(spacing: 8) {
            // Applied on release, so dragging doesn't send dozens of changes.
            Slider(value: $fans.customSpeed, in: 0...1) { Text("Custom fan speed") } onEditingChanged: { editing in
                if !editing { fans.customSpeedChanged() }
            }
            .labelsHidden()
            .controlSize(.small)
            Sub(targetText).frame(width: 66, alignment: .trailing)
        }
        .help("From the slowest speed your fans support to the fastest")
    }

    private var targetText: String {
        let speeds = fans.fans.map { $0.rpm(at: fans.customSpeed) }
        return "~\(Int((speeds.reduce(0, +) / Double(max(speeds.count, 1)) / 50).rounded() * 50).formatted()) rpm"
    }
}

/// External monitors with an on/off switch each. Hidden when none are connected.
struct MonitorsCard: View {
    @ObservedObject var controller: MonitorController

    var body: some View {
        if !controller.monitors.isEmpty {
            Card {
                HStack {
                    Title("Monitors", color: Palette.monitors)
                    Spacer()
                    if controller.monitors.count > 1 {
                        if controller.monitors.contains(where: { !$0.isOn }) {
                            Button("All on", action: controller.turnAllOn)
                        }
                        if controller.monitors.contains(where: \.isOn) {
                            Button("All off", action: controller.turnAllOff)
                        }
                    }
                }
                .controlSize(.mini)
                ForEach(controller.monitors) { monitor in
                    HStack {
                        Text(monitor.name).lineLimit(1).foregroundStyle(monitor.isOn ? .primary : .secondary)
                        Spacer()
                        if controller.missing.contains(monitor.id) {
                            Button("Forget") { controller.forget(monitor) }
                                .controlSize(.mini)
                                .help("Remove \(monitor.name) from this list if it's no longer connected")
                        }
                        Toggle(monitor.name, isOn: Binding(get: { monitor.isOn }, set: { controller.set(monitor, on: $0) }))
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .labelsHidden()
                    }
                }
                if let message = controller.message {
                    Note(message)
                } else if controller.monitors.contains(where: { !$0.isOn }) {
                    Note("Quitting Pulse turns monitors back on.")
                }
                if !controller.appsToAllow.isEmpty {
                    HStack(alignment: .firstTextBaseline) {
                        Note("Turning a monitor off won't resize windows of \(controller.appsToAllow.formatted(.list(type: .and))) until you allow it.")
                        Spacer()
                        Button("Allow…", action: controller.allowMovingWindows).controlSize(.mini)
                    }
                }
            }
            .disabled(controller.busy)
        }
    }
}

/// Small secondary text that may wrap.
private struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// CPU, memory and disk of the user's other computers. Hidden when there are none.
struct ComputersCard: View {
    @ObservedObject var computers: RemoteComputers

    var body: some View {
        if !computers.entries.isEmpty {
            Card {
                Title("Other computers", color: Palette.computers)
                ForEach(computers.entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(entry.computer.name).lineLimit(1)
                            Spacer()
                            if let r = entry.reading, entry.problem == nil {
                                Sub("\(Fmt.bytes(Double(r.diskFree), decimals: 0)) disk free")
                            } else if entry.problem == nil {
                                Sub("Connecting…")
                            }
                        }
                        if let problem = entry.problem {
                            Note(problem)
                        } else if let r = entry.reading {
                            HStack(spacing: 12) {
                                meter("CPU", Fmt.pct(r.cpu), r.cpu, Palette.cpu)
                                meter("Memory", "\(Fmt.gb(r.memoryUsed)) / \(Int((Double(r.memoryTotal) / 1_073_741_824).rounded())) GB",
                                      r.memoryFraction, Palette.memory)
                            }
                        }
                    }
                    // Dimmed: the numbers are from the last time the panel was open.
                    .opacity(entry.live || entry.reading == nil || entry.problem != nil ? 1 : 0.5)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func meter(_ title: String, _ value: String, _ fraction: Double, _ color: Color) -> some View {
        VStack(spacing: 3) {
            HStack { Sub(title); Spacer(); Sub(value) }
            SegmentedMeter(segments: [(fraction, color)], height: 4)
        }
    }
}

/// How much of the user's boat.dev plan is used, laid out like Boat's own usage page. Hidden on Macs without Boat.
struct BoatCard: View {
    @ObservedObject var boat: BoatAccount

    var body: some View {
        if boat.installed {
            Card {
                HStack {
                    Title("Boat", color: Palette.boat)
                    Spacer()
                    if let r = boat.reading {
                        if let end = r.periodEnd { Sub("\(r.ending ? "Ends" : "Renews") \(BoatReading.day(end))") }
                    } else if boat.problem == nil {
                        Sub("Checking…")
                    }
                }
                if let problem = boat.problem { Note(problem.text) }
                if let r = boat.reading {
                    VStack(alignment: .leading, spacing: 6) { rows(r) }
                        // Dimmed: the numbers are from an earlier check.
                        .opacity(boat.live ? 1 : 0.5)
                }
            }
        }
    }

    @ViewBuilder private func rows(_ r: BoatReading) -> some View {
        if r.planSeconds > 0 {
            row("Machine time", BoatReading.dollars(r.dollarsUsed), BoatReading.dollars(r.planDollars), r.fractionUsed)
            if let forecast = r.forecast { Note(forecast) }
        }
        Text("Starts").font(.system(size: 11))
        VStack(spacing: 6) {
            row("Last 24 hours", r.day, indent: Self.indent)
            row("Last hour", r.hour, indent: Self.indent)
            row("Last minute", r.minute, indent: Self.indent)
        }
        .padding(.leading, Self.indent)
        .overlay(alignment: .leading) { Rectangle().fill(Color.primary.opacity(0.15)).frame(width: 1).padding(.leading, 3) }
        row("Machines on", r.machines)
        if let snapshots = r.snapshots {
            row("Saved snapshots", snapshots)
            if let price = r.extraSnapshotDollars {
                Note("Past the plan, $\(price.formatted(.number.precision(.fractionLength(2...4)))) a day each from the wallet")
            }
        }
        if !r.canStart { Note("Boat won't start new machines right now.") }
    }

    private static let indent: CGFloat = 12

    private func row(_ title: String, _ meter: BoatReading.Meter, indent: CGFloat = 0) -> some View {
        row(title, "\(meter.used)", "\(meter.limit)", meter.fraction, indent: indent)
    }

    /// The bars line up, also in indented rows.
    private func row(_ title: String, _ used: String, _ limit: String, _ fraction: Double, indent: CGFloat = 0) -> some View {
        CloudUsageRow(title: title, used: used, limit: limit, fraction: fraction, color: Palette.boat, indent: indent)
    }
}

private struct CloudUsageRow: View {
    let title, used, limit: String
    let fraction: Double
    let color: Color
    var indent: CGFloat = 0

    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 11)).lineLimit(1).frame(width: 96 - indent, alignment: .leading)
            SegmentedMeter(segments: [(fraction, fraction >= 0.95 ? .red : fraction >= 0.8 ? .orange : color)], height: 4)
            (Text(used) + Text(" of \(limit)").foregroundStyle(.secondary))
                .font(.system(size: 11).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.8).frame(width: 90, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

struct InstaBoxCard: View {
    @ObservedObject var account: InstaBoxAccount
    var body: some View {
        if account.installed {
            InstaBoxContent(reading: account.reading, problem: account.problem, live: account.live)
        }
    }
}

struct InstaBoxContent: View {
    let reading: InstaBoxReading?
    let problem: InstaBoxAccount.Problem?
    let live: Bool
    private let color = Color.teal

    var body: some View {
        Card {
            HStack {
                Title("InstaBox", color: color)
                Spacer()
                if let reading { Sub(reading.heading) }
                else if problem == nil { Sub("Checking…") }
            }
            if let problem { Note(problem.text) }
            if let r = reading {
                VStack(alignment: .leading, spacing: 6) {
                    if let used = r.cost?.costUSD, let limit = r.cost?.allowanceUSD, limit > 0 {
                        CloudUsageRow(title: "Est. usage", used: InstaBoxReading.money(used), limit: InstaBoxReading.money(limit),
                                      fraction: min(1, max(0, used / limit)), color: color)
                    }
                    if let extra = r.cost?.overageUSD, extra > 0 {
                        Note("\(InstaBoxReading.money(extra)) over plan")
                    } else if r.cost?.creditRemainingUSD == 0, (r.cost?.allowanceUSD ?? 0) > 0 {
                        Note("Included credit used up.")
                    }
                    if let starts = r.cost?.starts {
                        if let windows = starts.windows, !windows.isEmpty {
                            Text("Starts").font(.system(size: 11))
                            VStack(spacing: 6) {
                                ForEach(windows, id: \.window) { window in
                                    row(window.title, window.used, window.allowance, indent: 12)
                                }
                            }
                            .padding(.leading, 12)
                            .overlay(alignment: .leading) { Rectangle().fill(Color.primary.opacity(0.15)).frame(width: 1).padding(.leading, 3) }
                        }
                        if let extra = starts.extraMonth, extra > 0 { Note("Extra starts this month · \(extra)") }
                        if starts.blocked {
                            Note("New starts are blocked.")
                        } else if let price = starts.nextStartUSD, price > 0 {
                            Note("Next start costs \(InstaBoxReading.money(price)).")
                        }
                    }
                    row("Machines", r.machines, r.machineLimit)
                    if let disk = r.allocatedDiskGiB {
                        if let included = r.includedDisk {
                            row("Disk included", disk, included, unit: " GiB")
                        }
                        if r.includedDisk == nil || (r.storageLimit != nil && r.storageLimit != r.includedDisk) {
                            row("Disk", disk, r.storageLimit, unit: " GiB")
                        }
                    }
                    Note(r.summary)
                }
                .opacity(live ? 1 : 0.5)
            }
        }
    }

    @ViewBuilder private func row(_ title: String, _ used: Int, _ limit: Int?, indent: CGFloat = 0, unit: String = "") -> some View {
        if let limit, limit > 0 {
            CloudUsageRow(title: title, used: "\(used)", limit: "\(limit)\(unit)",
                          fraction: BoatReading.Meter(used: used, limit: limit).fraction, color: color, indent: indent)
        } else {
            HStack { Text(title); Spacer(); Text(limit == 0 ? "\(used) of 0\(unit)" : "\(used)\(unit)") }.font(.system(size: 11).monospacedDigit())
        }
    }
}
