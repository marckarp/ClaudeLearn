// Draws the app icon: swift scripts/make-icon.swift <folder.iconset>
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
func color(_ hex: Int, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
}
/// A speech bubble (ask) around a play button (watch), on a 1024-point canvas.
func draw() {
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    NSGraphicsContext.saveGraphicsState()
    let drop = NSShadow(); drop.shadowColor = .black.withAlphaComponent(0.3); drop.shadowBlurRadius = 24; drop.shadowOffset = NSSize(width: 0, height: -10); drop.set()
    color(0x3B3BD6).setFill(); tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: color(0x27B7C9), ending: color(0x4A2FD0))!.draw(in: tile, angle: -60)

    NSColor.white.set(); bubble().fill()
    color(0x4334CF).set(); play(505, 562, 215).fill()
}
func bubble() -> NSBezierPath {
    let p = NSBezierPath(); let x0 = 232.0, x1 = 792.0, y0 = 352.0, y1 = 772.0, r = 130.0
    p.move(to: NSPoint(x: 520, y: y0)); p.line(to: NSPoint(x: x1-r, y: y0))
    p.appendArc(withCenter: NSPoint(x: x1-r, y: y0+r), radius: r, startAngle: 270, endAngle: 360)
    p.appendArc(withCenter: NSPoint(x: x1-r, y: y1-r), radius: r, startAngle: 0, endAngle: 90)
    p.appendArc(withCenter: NSPoint(x: x0+r, y: y1-r), radius: r, startAngle: 90, endAngle: 180)
    p.appendArc(withCenter: NSPoint(x: x0+r, y: y0+r), radius: r, startAngle: 180, endAngle: 250)
    p.line(to: NSPoint(x: 312, y: 240)); p.appendArc(withCenter: NSPoint(x: 326, y: 236), radius: 14, startAngle: 170, endAngle: 310); p.close(); return p
}
func play(_ cx: Double, _ cy: Double, _ s: Double) -> NSBezierPath {
    let pts = [(-0.42, 0.55), (0.6, 0.0), (-0.42, -0.55)].map { NSPoint(x: cx + $0.0*s, y: cy + $0.1*s) }, r = s*0.12
    let p = NSBezierPath(); p.move(to: NSPoint(x: (pts[2].x+pts[0].x)/2, y: cy))
    for i in 0..<3 { p.appendArc(from: pts[i], to: pts[(i+1)%3], radius: r) }
    p.close(); return p
}
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let n = points * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let t = NSAffineTransform(); t.scale(by: CGFloat(n) / 1024); t.concat()
        draw()
        try rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
    }
}
