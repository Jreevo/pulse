import AppKit

/// Everything the menu bar item shows. Equatable so unchanged ticks skip redrawing.
struct MenuBarContent: Equatable {
    var style: MenuBarStyle
    var showCPU: Bool
    var showRAM: Bool
    var showNet: Bool
    var cpu: Double
    var cpuHistory: [Double]
    var memory: Double
    var pressure: MemoryPressure
    var down: Double
    var up: Double
    var downHistory: [Double]
    var upHistory: [Double]
    var isDark: Bool
}

/// Draws the menu bar item directly with AppKit/Core Graphics.
///
/// This used to be a SwiftUI view rendered through `ImageRenderer`, which runs SwiftUI's render
/// pipeline (RenderBox + Metal) and a pixel readback every tick — most of Pulse's idle CPU. A few
/// lines, a capsule and some text are far cheaper to draw by hand, and a drawing-handler NSImage is
/// only rasterized when the status bar actually displays it, at the right scale for that screen.
enum MenuBarRenderer {
    static let height: CGFloat = 22
    private static let graphSamples = 20

    private struct Element {
        var width: CGFloat
        var draw: (CGFloat) -> Void   // x origin; coordinates are unflipped (y up), height 22
    }

    static func image(_ c: MenuBarContent) -> NSImage {
        let elements: [Element]
        let spacing: CGFloat
        switch c.style {
        case .numbers: elements = numbers(c); spacing = 9
        case .graphs: elements = graphs(c); spacing = 7
        case .ring: elements = [ring(c)]; spacing = 0
        }
        let padding: CGFloat = 1
        let width = elements.map(\.width).reduce(0, +) + spacing * CGFloat(max(elements.count - 1, 0)) + padding * 2
        let image = NSImage(size: NSSize(width: ceil(width), height: height), flipped: false) { _ in
            var x = padding
            for e in elements {
                e.draw(x)
                x += e.width + spacing
            }
            return true
        }
        // Numbers are monochrome: a template image lets macOS tint it like any other menu bar item.
        image.isTemplate = c.style == .numbers
        return image
    }

    // MARK: Numbers

    private static func numbers(_ c: MenuBarContent) -> [Element] {
        let ink = NSColor.black   // template image: only alpha matters
        var out: [Element] = []
        if c.showCPU { out.append(tagged("CPU", Fmt.pct(c.cpu), ink: ink)) }
        if c.showRAM { out.append(tagged("RAM", Fmt.pct(c.memory), ink: ink)) }
        if c.showNet {
            // Arrows sit in a fixed left column and values right-align in a fixed-width column, so
            // neither the arrows nor the item's width move as the digits change.
            let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
            let upArrow = text("↑", font, ink), downArrow = text("↓", font, ink)
            let upValue = text(Fmt.compactRate(c.up), font, ink)
            let downValue = text(Fmt.compactRate(c.down), font, ink)
            let arrowW = ceil(max(upArrow.size().width, downArrow.size().width))
            let widestValue = ["999K", "9.9M", "999M", "9.9G"]
                .map { text($0, font, ink).size().width }.max() ?? 0
            let valueW = ceil(max(widestValue, upValue.size().width, downValue.size().width))
            let gap: CGFloat = 3
            let w = arrowW + gap + valueW
            let lineH = upValue.size().height
            let total = lineH * 2 - 1
            out.append(Element(width: w) { x in
                let bottom = (height - total) / 2
                let top = bottom + lineH - 1
                downArrow.draw(at: NSPoint(x: x, y: bottom))
                upArrow.draw(at: NSPoint(x: x, y: top))
                downValue.draw(at: NSPoint(x: x + w - downValue.size().width, y: bottom))
                upValue.draw(at: NSPoint(x: x + w - upValue.size().width, y: top))
            })
        }
        if out.isEmpty {
            let t = text("Pulse", .systemFont(ofSize: 12, weight: .medium), ink)
            out.append(Element(width: ceil(t.size().width)) { x in
                t.draw(at: NSPoint(x: x, y: (height - t.size().height) / 2))
            })
        }
        return out
    }

    private static func tagged(_ label: String, _ value: String, ink: NSColor) -> Element {
        let l = text(label, .systemFont(ofSize: 8.5, weight: .bold), ink.withAlphaComponent(0.65))
        let v = text(value, .monospacedDigitSystemFont(ofSize: 12, weight: .medium), ink)
        let valueW = max(30, ceil(v.size().width))   // fixed minimum width stops the menu bar jiggling
        let labelW = ceil(l.size().width)
        let vSize = v.size()
        return Element(width: labelW + 3 + valueW) { x in
            let vy = (height - vSize.height) / 2
            v.draw(at: NSPoint(x: x + labelW + 3 + valueW - vSize.width, y: vy))
            // Align the small label's baseline with the value's.
            let baseline = vy - NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium).descender
            let lFont = NSFont.systemFont(ofSize: 8.5, weight: .bold)
            l.draw(at: NSPoint(x: x, y: baseline + lFont.descender))
        }
    }

    // MARK: Mini graphs

    private static func graphs(_ c: MenuBarContent) -> [Element] {
        let ink: NSColor = c.isDark ? .white : .black
        var out: [Element] = []
        if c.showCPU {
            let values = Array(c.cpuHistory.suffix(graphSamples))
            out.append(cell("CPU", graphWidth: 30, ink: ink) { rect in
                drawGraph(values, max: 1, in: rect, color: .systemBlue, lineWidth: 1.4, fill: true)
            })
        }
        if c.showRAM {
            let color: NSColor = switch c.pressure {
            case .normal: .systemPurple
            case .warning: .systemOrange
            case .critical: .systemRed
            }
            out.append(cell("MEM", graphWidth: 26, ink: ink) { rect in
                let bar = NSRect(x: rect.minX, y: rect.midY - 3, width: rect.width, height: 6)
                let capsule = NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3)
                ink.withAlphaComponent(0.12).setFill()
                capsule.fill()
                NSGraphicsContext.saveGraphicsState()
                capsule.addClip()
                color.setFill()
                NSRect(x: bar.minX, y: bar.minY, width: bar.width * CGFloat(min(max(c.memory, 0), 1)), height: bar.height).fill()
                NSGraphicsContext.restoreGraphicsState()
            })
        }
        if c.showNet {
            let down = Array(c.downHistory.suffix(graphSamples))
            let up = Array(c.upHistory.suffix(graphSamples))
            let maxNet = max(down.max() ?? 0, up.max() ?? 0, 50_000)
            out.append(cell("NET", graphWidth: 30, ink: ink) { rect in
                drawGraph(down, max: maxNet, in: rect, color: .systemTeal, lineWidth: 1.4, fill: true)
                drawGraph(up, max: maxNet, in: rect, color: .systemPink, lineWidth: 1.1, fill: false)
            })
        }
        if out.isEmpty { out.append(ring(c)) }
        return out
    }

    /// A 13-pt-tall graph with a tiny caption underneath, vertically centred in the bar.
    private static func cell(_ label: String, graphWidth: CGFloat, ink: NSColor, graph: @escaping (NSRect) -> Void) -> Element {
        let font = NSFont.systemFont(ofSize: 6.5, weight: .bold)
        let caption = NSAttributedString(string: label, attributes: [
            .font: font, .foregroundColor: ink.withAlphaComponent(0.55), .kern: 0.4,
        ])
        let capSize = caption.size()
        let width = max(graphWidth, ceil(capSize.width))
        let graphH: CGFloat = 13
        return Element(width: width) { x in
            let bottom = (height - graphH - capSize.height) / 2
            caption.draw(at: NSPoint(x: x + (width - capSize.width) / 2, y: bottom))
            graph(NSRect(x: x + (width - graphWidth) / 2, y: bottom + capSize.height, width: graphWidth, height: graphH))
        }
    }

    private static func drawGraph(_ values: [Double], max maxValue: Double, in rect: NSRect,
                                  color: NSColor, lineWidth: CGFloat, fill: Bool) {
        guard values.count > 1, maxValue > 0 else { return }
        let step = rect.width / CGFloat(values.count - 1)
        let points = values.enumerated().map { i, v in
            NSPoint(x: rect.minX + CGFloat(i) * step,
                    y: rect.minY + 0.5 + CGFloat(min(max(v / maxValue, 0), 1)) * (rect.height - 1))
        }
        let line = NSBezierPath()
        line.move(to: points[0])
        points.dropFirst().forEach { line.line(to: $0) }
        if fill {
            let area = line.copy() as! NSBezierPath
            area.line(to: NSPoint(x: rect.maxX, y: rect.minY))
            area.line(to: NSPoint(x: rect.minX, y: rect.minY))
            area.close()
            color.withAlphaComponent(0.18).setFill()
            area.fill()
        }
        line.lineWidth = lineWidth
        line.lineCapStyle = .round
        line.lineJoinStyle = .round
        color.setStroke()
        line.stroke()
    }

    // MARK: Single icon

    private static func ring(_ c: MenuBarContent) -> Element {
        let ink: NSColor = c.isDark ? .white : .black
        let color = Health.of(cpu: c.cpu, pressure: c.pressure).nsColor
        let size: CGFloat = 14, lineWidth: CGFloat = 2.6, pad: CGFloat = 2
        return Element(width: size + pad * 2) { x in
            let center = NSPoint(x: x + pad + size / 2, y: height / 2)
            let radius = (size - lineWidth) / 2
            let track = NSBezierPath()
            track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
            track.lineWidth = lineWidth
            ink.withAlphaComponent(0.22).setStroke()
            track.stroke()
            // Fill clockwise from 12 o'clock.
            let fraction = max(0.02, min(c.cpu, 1))
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * fraction, clockwise: true)
            arc.lineWidth = lineWidth
            arc.lineCapStyle = .round
            color.setStroke()
            arc.stroke()
        }
    }

    private static func text(_ s: String, _ font: NSFont, _ color: NSColor) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
    }
}
