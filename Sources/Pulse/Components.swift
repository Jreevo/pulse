import SwiftUI

enum Palette {
    static let cpu = Color.blue
    static let memory = Color.purple
    static let wired = Color.orange
    static let compressed = Color.green
    static let down = Color.teal
    static let up = Color.pink
    static let disk = Color.orange
    static let battery = Color.green
}

/// Overall health, used by the single-icon style and status dots.
enum Health {
    case good, busy, strained
    var color: Color {
        switch self {
        case .good: .green
        case .busy: .orange
        case .strained: .red
        }
    }

    static func of(cpu: Double, pressure: MemoryPressure) -> Health {
        if cpu >= 0.85 || pressure == .critical { return .strained }
        if cpu >= 0.6 || pressure == .warning { return .busy }
        return .good
    }
}

/// A line graph of recent values, optionally filled underneath.
struct Sparkline: Shape {
    var values: [Double]
    var maxValue: Double
    var filled = false

    func path(in rect: CGRect) -> Path {
        var p = Path()
        guard values.count > 1, maxValue > 0 else { return p }
        let step = rect.width / CGFloat(values.count - 1)
        func point(_ i: Int) -> CGPoint {
            let v = min(max(values[i] / maxValue, 0), 1)
            return CGPoint(x: rect.minX + CGFloat(i) * step, y: rect.maxY - CGFloat(v) * (rect.height - 1) - 0.5)
        }
        p.move(to: point(0))
        for i in 1..<values.count { p.addLine(to: point(i)) }
        if filled {
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.closeSubpath()
        }
        return p
    }
}

struct Graph: View {
    var values: [Double]
    var maxValue: Double
    var color: Color
    var lineWidth: CGFloat = 1.5
    var fill = true

    var body: some View {
        ZStack {
            if fill { Sparkline(values: values, maxValue: maxValue, filled: true).fill(color.opacity(0.18)) }
            Sparkline(values: values, maxValue: maxValue)
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        }
    }
}

/// Horizontal bar made of coloured segments (fractions of the whole).
struct SegmentedMeter: View {
    var segments: [(Double, Color)]
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                    Rectangle().fill(seg.1).frame(width: geo.size.width * CGFloat(min(max(seg.0, 0), 1)))
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: height)
        .background(Color.primary.opacity(0.12))
        .clipShape(Capsule())
    }
}

struct Ring: View {
    var fraction: Double
    var color: Color
    var track: Color
    var lineWidth: CGFloat

    var body: some View {
        ZStack {
            Circle().stroke(track, lineWidth: lineWidth)
            Circle().trim(from: 0, to: max(0.02, min(fraction, 1)))
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }
}
