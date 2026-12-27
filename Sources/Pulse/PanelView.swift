import SwiftUI

struct PanelActions {
    var openActivityMonitor: () -> Void
    var openSettings: () -> Void
    var quit: () -> Void
}

enum PanelTab: String, CaseIterable {
    case thisMac, remote, controls

    var title: String {
        switch self {
        case .thisMac: "This Mac"
        case .remote: "Remote"
        case .controls: "Controls"
        }
    }
}

struct PanelView: View {
    @AppStorage("panelTab") private var tab = PanelTab.thisMac
    @ObservedObject var monitor: SystemMonitor
    @ObservedObject var prefs = Prefs.shared
    @ObservedObject var monitors: MonitorController
    @ObservedObject var fans: FanController
    @ObservedObject var computers: RemoteComputers
    @ObservedObject var boat: BoatAccount
    @ObservedObject var instaBox: InstaBoxAccount
    let actions: PanelActions
    var maximumHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            HStack(spacing: 2) {
                ForEach(PanelTab.allCases, id: \.self) { item in
                    let warning = needsAttention(item)
                    Button {
                        tab = item
                    } label: {
                        Text(item.title)
                            .font(.system(size: 12, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 24)
                            .background(.primary.opacity(tab == item ? 0.20 : 0), in: RoundedRectangle(cornerRadius: 5))
                            .overlay(alignment: .trailing) {
                                if warning {
                                    Circle().fill(.orange).frame(width: 6, height: 6).padding(.trailing, 8)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("pulse.tab." + item.rawValue)
                    .accessibilityLabel(item.title + (warning ? ", needs attention" : ""))
                    .accessibilityAddTraits(tab == item ? .isSelected : [])
                }
            }
            .padding(2)
            .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))

            PanelBody { page }
                .id(tab) // A long Remote list must not carry its scroll position to another tab.
                .layoutPriority(-1)
            footer
        }
        .padding(12)
        .frame(width: 340)
        .frame(maxHeight: maximumHeight)
        .font(.system(size: 12))
        .onChange(of: tab, initial: true) { _, selection in
            guard monitor.panelVisible else { return }
            monitor.topAppsVisible = selection == .thisMac
            fans.controlsVisible = selection == .controls
            monitors.controlsVisible = selection == .controls
        }
    }

    @ViewBuilder private var page: some View {
        switch tab {
        case .thisMac:
            cpuCard
            memoryCard
            networkCard
            HStack(alignment: .top, spacing: 8) {
                diskCard
                if monitor.battery.present { batteryCard }
            }
            TopApps(monitor: monitor, prefs: prefs)
        case .remote:
            if computers.entries.isEmpty && !instaBox.installed && !boat.installed {
                Card {
                    if computers.checkingForComputers {
                        Text("Checking for computers…").foregroundStyle(.secondary)
                    } else {
                        Text("No remote usage to show.").fontWeight(.semibold)
                        Button("Add a computer in Settings…", action: actions.openSettings)
                            .buttonStyle(.link)
                    }
                }
            } else {
                ComputersCard(computers: computers)
                InstaBoxCard(account: instaBox)
                BoatCard(boat: boat)
            }
        case .controls:
            if fans.fans.isEmpty && monitors.monitors.isEmpty {
                Card { Text("No fans or external monitors detected.").foregroundStyle(.secondary) }
            } else {
                FansCard(fans: fans)
                MonitorsCard(controller: monitors)
            }
        }
    }

    private func needsAttention(_ item: PanelTab) -> Bool {
        switch item {
        case .thisMac:
            return monitor.memory.pressure != .normal || monitor.cpu.total >= 0.85
                || (monitor.disk.total > 0 && Double(monitor.disk.available) < prefs.diskThresholdGB * 1e9)
                || (prefs.tempAlert && (monitor.temperature ?? 0) >= prefs.tempThreshold)
        case .remote:
            return computers.entries.contains { $0.problem != nil }
                || (instaBox.installed && (instaBox.problem != nil || instaBox.reading?.needsAttention == true))
                || (boat.installed && (boat.problem != nil || (boat.live && boat.reading?.needsAttention == true)))
        case .controls:
            return (!fans.fans.isEmpty && (!fans.readable || (fans.canControl && (fans.note != nil || fans.otherFanApp))))
                || monitors.message != nil || !monitors.missing.isEmpty || !monitors.appsToAllow.isEmpty
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(SystemInfo.computerName).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Spacer()
            Text("\(SystemInfo.chip.replacingOccurrences(of: "Apple ", with: "")) · up \(Fmt.duration(SystemInfo.uptime))")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 2)
    }

    // MARK: CPU

    private var cpuCard: some View {
        Card {
            HStack {
                Title("CPU", color: Palette.cpu)
                Spacer()
                Big(Fmt.pct(monitor.cpu.total))
            }
            Graph(values: monitor.cpuHistory.values, maxValue: 1, color: Palette.cpu)
                .frame(height: 34)
            CoreBars(loads: monitor.cpu.perCore)
                .frame(height: 16)
            HStack {
                Sub("User \(Fmt.pct(monitor.cpu.user)) · System \(Fmt.pct(monitor.cpu.system))")
                Spacer()
                Sub("Load \(String(format: "%.2f", monitor.cpu.load1))" + (monitor.temperature.map { String(format: " · %.0f°C", $0) } ?? ""))
            }
        }
    }

    // MARK: Memory

    private var memoryCard: some View {
        let m = monitor.memory
        let total = Double(max(m.total, 1))
        return Card {
            HStack(alignment: .firstTextBaseline) {
                Title("Memory", color: Palette.memory)
                Spacer()
                Big(Fmt.gb(m.used))
                Sub("/ \(Int((Double(m.total) / 1_073_741_824).rounded())) GB")
            }
            SegmentedMeter(segments: [
                (Double(m.app) / total, Palette.memory),
                (Double(m.wired) / total, Palette.wired),
                (Double(m.compressed) / total, Palette.compressed),
            ])
            HStack(spacing: 10) {
                Legend("App", Palette.memory); Legend("Wired", Palette.wired)
                Legend("Compressed", Palette.compressed); Legend("Free", .primary.opacity(0.25))
            }
            HStack {
                HStack(spacing: 3) {
                    Sub("Pressure:")
                    Text(pressureText).font(.system(size: 10.5)).foregroundStyle(pressureColor)
                }
                Spacer()
                Sub("Swap \(Fmt.bytes(m.swapUsed))")
            }
        }
    }

    private var pressureText: String {
        switch monitor.memory.pressure { case .normal: "Normal"; case .warning: "Elevated"; case .critical: "Critical" }
    }
    private var pressureColor: Color {
        switch monitor.memory.pressure { case .normal: .green; case .warning: .orange; case .critical: .red }
    }

    // MARK: Network

    private var networkCard: some View {
        let n = monitor.network
        let maxV = max(monitor.downHistory.values.max() ?? 0, monitor.upHistory.values.max() ?? 0, 100_000)
        return Card {
            HStack {
                Title("Network", color: Palette.down)
                Sub("· \(n.interfaceKind)")
                Spacer()
                HStack(spacing: 8) {
                    rate("↑", n.upPerSec, Palette.up)
                    rate("↓", n.downPerSec, Palette.down)
                }
            }
            ZStack {
                Graph(values: monitor.downHistory.values, maxValue: maxV, color: Palette.down)
                Graph(values: monitor.upHistory.values, maxValue: maxV, color: Palette.up, fill: false)
            }
            .frame(height: 34)
            HStack {
                Sub("Today ↓ \(Fmt.bytes(monitor.todayDown)) · ↑ \(Fmt.bytes(monitor.todayUp))")
                Spacer()
                Sub(n.ipAddress)
            }
        }
    }

    private func rate(_ arrow: String, _ v: Double, _ c: Color) -> some View {
        HStack(spacing: 2) {
            Text(arrow).foregroundStyle(c)
            Text(Fmt.rate(v)).monospacedDigit()
        }
        .font(.system(size: 11, weight: .medium))
    }

    // MARK: Disk & battery

    private var diskCard: some View {
        let d = monitor.disk
        return Card {
            HStack {
                Title("Disk", color: Palette.disk)
                Spacer()
                Sub("\(Fmt.bytes(Double(d.available), decimals: 0)) free")
            }
            SegmentedMeter(segments: [(d.fraction, Palette.disk)])
            Sub("R \(Fmt.rate(d.readPerSec)) · W \(Fmt.rate(d.writePerSec))")
        }
    }

    private var batteryCard: some View {
        let b = monitor.battery
        return Card {
            HStack {
                Title("Battery", color: Palette.battery)
                Spacer()
                Sub(Fmt.pct(b.percent) + (b.charging ? " ⚡︎" : ""))
            }
            SegmentedMeter(segments: [(b.percent, b.percent < 0.2 ? .red : Palette.battery)])
            Sub(batteryDetail)
        }
    }

    private var batteryDetail: String {
        let b = monitor.battery
        var parts: [String] = []
        if let m = b.minutesRemaining {
            parts.append("\(Fmt.duration(Double(m) * 60)) \(b.charging ? "to full" : "left")")
        } else if b.onAC {
            parts.append(b.charging ? "Charging" : "On power")
        }
        if let h = b.health { parts.append("\(Fmt.pct(h)) health") }
        return parts.joined(separator: " · ")
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 6) {
            Divider()
            HStack {
                FooterButton("Activity Monitor", action: actions.openActivityMonitor)
                Spacer()
                FooterButton("Settings…", shortcut: "⌘,", action: actions.openSettings)
                    .keyboardShortcut(",", modifiers: .command)
                FooterButton("Quit", shortcut: "⌘Q", action: actions.quit)
                    .keyboardShortcut("q", modifiers: .command)
            }
        }
    }
}

private struct TopApps: View {
    @ObservedObject var monitor: SystemMonitor
    @ObservedObject var prefs: Prefs

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("TOP APPS").font(.system(size: 10, weight: .medium)).kerning(0.6).foregroundStyle(.tertiary)
                Spacer()
                Picker("Sort Top Apps by", selection: $prefs.processSort) {
                    Text("CPU").tag(ProcessSort.cpu)
                    Text("Memory").tag(ProcessSort.memory)
                }
                .pickerStyle(.segmented)
                .controlSize(.mini)
                .labelsHidden()
                .frame(width: 110)
            }
            .padding(.horizontal, 2)

            let top = sortedProcesses
            if top.isEmpty {
                Sub("Measuring…").padding(.horizontal, 2).padding(.vertical, 3)
            }
            ForEach(top) { p in
                HStack {
                    Text(p.name).lineLimit(1).truncationMode(.tail)
                    if p.isSystem {
                        Text("system")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                            .help("Runs under a system account: part of macOS or a background service, not an app you opened")
                    }
                    Spacer(minLength: 6)
                    Text(String(format: "%.1f%%", p.cpu)).monospacedDigit()
                        .foregroundStyle(prefs.processSort == .cpu ? .primary : .secondary)
                        .frame(width: 52, alignment: .trailing)
                    Text(Fmt.bytes(p.memory)).monospacedDigit()
                        .foregroundStyle(prefs.processSort == .memory ? .primary : .secondary)
                        .frame(width: 62, alignment: .trailing)
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 1.5)
            }
        }
    }

    private var sortedProcesses: [ProcessGroup] {
        let list = monitor.processes
        let sorted = prefs.processSort == .cpu
            ? list.sorted { $0.cpu > $1.cpu }
            : list.sorted { $0.memory > $1.memory }
        return Array(sorted.prefix(5))
    }
}

/// Keep the header, selector and actions outside the scrolling area. Reevaluate the
/// fit when readings arrive, a control expands or the selected tab changes.
struct PanelBody<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            stack.fixedSize(horizontal: false, vertical: true)
            ScrollView { stack }
        }
    }

    private var stack: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension BoatReading {
    var needsAttention: Bool { !canStart || (planSeconds > 0 && secondsLeft <= 0) }
}

extension InstaBoxReading {
    var needsAttention: Bool {
        cost?.starts?.blocked == true || (cost?.starts?.nextStartUSD ?? 0) > 0
            || (cost?.overageUSD ?? 0) > 0
            || (cost?.creditRemainingUSD == 0 && (cost?.allowanceUSD ?? 0) > 0)
    }
}

// MARK: - Small building blocks

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 6) { content }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

struct Title: View {
    let text: String, color: Color
    init(_ text: String, color: Color) { self.text = text; self.color = color }
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).fontWeight(.semibold)
        }
    }
}

private struct Big: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.system(size: 15, weight: .semibold).monospacedDigit()) }
}

struct Sub: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
    }
}

private struct Legend: View {
    let text: String, color: Color
    init(_ text: String, _ color: Color) { self.text = text; self.color = color }
    var body: some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }
}

private struct CoreBars: View {
    let loads: [Double]
    var body: some View {
        GeometryReader { geo in
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(Array(loads.enumerated()), id: \.offset) { _, load in
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(load > 0.85 ? Color.red : load > 0.6 ? .orange : Palette.cpu)
                            .frame(height: max(2, geo.size.height * CGFloat(load)))
                    }
                    .frame(maxWidth: .infinity)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 1.5))
                }
            }
        }
        .help("One bar per CPU core")
    }
}

struct FooterButton: View {
    let title: String, shortcut: String?, action: () -> Void
    @State private var hover = false
    init(_ title: String, shortcut: String? = nil, action: @escaping () -> Void) {
        self.title = title; self.shortcut = shortcut; self.action = action
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                if let shortcut { Text(shortcut).foregroundStyle(.tertiary) }
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(hover ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
