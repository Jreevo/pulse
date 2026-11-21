// Draws the Pulse app icon (gauge ring + heartbeat line) into an .iconset.
import AppKit

let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.1
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let bg = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGradient(colors: [NSColor(red: 0.11, green: 0.17, blue: 0.39, alpha: 1),
                        NSColor(red: 0.42, green: 0.18, blue: 0.44, alpha: 1)])!.draw(in: bg, angle: -60)

    let c = NSPoint(x: s / 2, y: s / 2), r = rect.width * 0.32, lw = rect.width * 0.075
    let track = NSBezierPath(); track.appendArc(withCenter: c, radius: r, startAngle: 0, endAngle: 360)
    track.lineWidth = lw; NSColor.white.withAlphaComponent(0.15).setStroke(); track.stroke()
    let arc = NSBezierPath(); arc.appendArc(withCenter: c, radius: r, startAngle: 90, endAngle: -150, clockwise: true)
    arc.lineWidth = lw; arc.lineCapStyle = .round
    NSColor(red: 0.37, green: 0.88, blue: 0.75, alpha: 1).setStroke(); arc.stroke()

    let w = r * 1.25
    let pts: [(CGFloat, CGFloat)] = [(-1, 0), (-0.45, 0), (-0.25, 0.45), (0, -0.55), (0.22, 0.25), (0.4, 0), (1, 0)]
    let line = NSBezierPath()
    for (i, p) in pts.enumerated() {
        let pt = NSPoint(x: c.x + p.0 * w * 0.62, y: c.y + p.1 * w * 0.62)
        i == 0 ? line.move(to: pt) : line.line(to: pt)
    }
    line.lineWidth = lw * 0.7; line.lineCapStyle = .round; line.lineJoinStyle = .round
    NSColor.white.setStroke(); line.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try! draw(base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
    try! draw(base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
}
