import SwiftUI

/// What gets drawn into the menu bar. Rendered to an image each tick.
struct MenuBarLabel: View {
    let style: MenuBarStyle
    let showCPU: Bool
    let showRAM: Bool
    let showNet: Bool
    let cpu: Double
    let cpuHistory: [Double]
    let memory: Double
    let pressure: MemoryPressure
    let down: Double
    let up: Double
    let downHistory: [Double]
    let upHistory: [Double]
    let isDark: Bool

    private var ink: Color { isDark ? .white : .black }
    private var track: Color { ink.opacity(0.22) }

    var body: some View {
        content
            .frame(height: 22)
            .padding(.horizontal, 1)
            .fixedSize()
    }

    @ViewBuilder private var content: some View {
        switch style {
        case .numbers: numbers
        case .graphs: graphs
        case .ring: ring
        }
    }

    // Numbers: rendered as a template image so macOS tints it like any other menu bar item.
    private var numbers: some View {
        HStack(spacing: 9) {
            if showCPU { tagged("CPU", Fmt.pct(cpu), width: 30) }
            if showRAM { tagged("RAM", Fmt.pct(memory), width: 30) }
            if showNet {
                VStack(alignment: .trailing, spacing: -1) {
                    Text("↑ " + Fmt.compactRate(up))
                    Text("↓ " + Fmt.compactRate(down))
                }
                .font(.system(size: 9, weight: .medium).monospacedDigit())
                .frame(minWidth: 38, alignment: .trailing)
            }
            if !showCPU && !showRAM && !showNet { Text("Pulse").font(.system(size: 12, weight: .medium)) }
        }
        .foregroundStyle(ink)
    }

    private func tagged(_ label: String, _ value: String, width: CGFloat) -> some View {
        HStack(spacing: 3) {
            Text(label).font(.system(size: 8.5, weight: .bold)).opacity(0.65)
            Text(value).font(.system(size: 12, weight: .medium).monospacedDigit())
                .frame(minWidth: width, alignment: .trailing)
        }
    }

    // Mini graphs: colored, small, glanceable trends.
    private var graphs: some View {
        HStack(spacing: 7) {
            if showCPU {
                graphCell("CPU") {
                    Graph(values: Array(cpuHistory.suffix(20)), maxValue: 1, color: Palette.cpu, lineWidth: 1.4)
                        .frame(width: 30, height: 13)
                }
            }
            if showRAM {
                graphCell("MEM") {
                    SegmentedMeter(segments: [(memory, pressureColor)], height: 6)
                        .environment(\.colorScheme, isDark ? .dark : .light)
                        .frame(width: 26, height: 13)
                }
            }
            if showNet {
                let maxNet = max(downHistory.suffix(20).max() ?? 0, upHistory.suffix(20).max() ?? 0, 50_000)
                graphCell("NET") {
                    ZStack {
                        Graph(values: Array(downHistory.suffix(20)), maxValue: maxNet, color: Palette.down, lineWidth: 1.4)
                        Graph(values: Array(upHistory.suffix(20)), maxValue: maxNet, color: Palette.up, lineWidth: 1.1, fill: false)
                    }
                    .frame(width: 30, height: 13)
                }
            }
            if !showCPU && !showRAM && !showNet { ring }
        }
    }

    private func graphCell<V: View>(_ label: String, @ViewBuilder _ graph: () -> V) -> some View {
        VStack(spacing: 0) {
            graph()
            Text(label).font(.system(size: 6.5, weight: .bold)).foregroundStyle(ink.opacity(0.55)).kerning(0.4)
        }
    }

    private var pressureColor: Color {
        switch pressure {
        case .normal: Palette.memory
        case .warning: .orange
        case .critical: .red
        }
    }

    // Single icon: ring fills with CPU and changes colour when the Mac is strained.
    private var ring: some View {
        Ring(fraction: cpu, color: Health.of(cpu: cpu, pressure: pressure).color, track: track, lineWidth: 2.6)
            .frame(width: 14, height: 14)
            .padding(.horizontal, 2)
    }
}
