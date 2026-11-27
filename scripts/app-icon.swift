// Draws Remote's app icon, two displays on a graphite macOS tile, as an iconset:
//   swift scripts/app-icon.swift <dir.iconset>     then: iconutil -c icns <dir.iconset> -o AppIcon.icns
// scripts/bundle.sh does both and caches the .icns in build/ until this file changes. The design is in 1024-point
// canvas coordinates (origin bottom left), drawn at each pixel size, not scaled down from one bitmap.
import AppKit

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write("usage: app-icon.swift <out.iconset>\n".data(using: .utf8)!)
    exit(2)
}
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }

/// The macOS icon shape: a superellipse, which gives the continuous corners a plain rounded rectangle lacks.
func squircle(_ r: NSRect, n: CGFloat = 5) -> NSBezierPath {
    let path = NSBezierPath()
    let a = r.width / 2, b = r.height / 2
    for i in 0...720 {
        let t = CGFloat(i) / 720 * 2 * .pi
        let ct = cos(t), st = sin(t)
        let pt = NSPoint(x: r.midX + a * (ct < 0 ? -1 : 1) * pow(abs(ct), 2 / n),
                         y: r.midY + b * (st < 0 ? -1 : 1) * pow(abs(st), 2 / n))
        i == 0 ? path.move(to: pt) : path.line(to: pt)
    }
    path.close()
    return path
}

func withShadow(alpha: CGFloat, blur: CGFloat, dy: CGFloat, _ draw: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    let s = NSShadow()
    s.shadowColor = NSColor.black.withAlphaComponent(alpha)
    s.shadowBlurRadius = blur
    s.shadowOffset = NSSize(width: 0, height: dy)
    s.set()
    draw()
    NSGraphicsContext.restoreGraphicsState()
}

func display(_ frame: NSRect, bezel: NSColor, screen: [NSColor]) {
    let radius: CGFloat = 32, border: CGFloat = 20
    bezel.setFill()
    NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius).fill()
    let inner = frame.insetBy(dx: border, dy: border)
    NSGradient(colors: screen)!.draw(in: NSBezierPath(roundedRect: inner, xRadius: radius - border / 2,
                                                       yRadius: radius - border / 2), angle: -90)
}

func draw() {
    // Apple's grid: an 824-point shape in the 1024 canvas, a little above centre, with a soft shadow.
    let tile = squircle(NSRect(x: 100, y: 110, width: 824, height: 824))
    withShadow(alpha: 0.30, blur: 28, dy: -12) {
        rgb(0.12, 0.12, 0.14).setFill()
        tile.fill()
    }
    NSGradient(colors: [rgb(0.31, 0.32, 0.35), rgb(0.12, 0.12, 0.14)])!.draw(in: tile, angle: -90)
    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.16), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: 100, y: 640, width: 824, height: 294), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // The display behind: the other Mac.
    display(NSRect(x: 214, y: 500, width: 430, height: 282),
            bezel: rgb(0.60, 0.62, 0.66), screen: [rgb(0.36, 0.38, 0.42), rgb(0.26, 0.27, 0.30)])

    // The display in front, with its stand, casting a shadow on the one behind.
    let front = NSRect(x: 338, y: 340, width: 476, height: 312)
    let bezel = rgb(0.88, 0.89, 0.91), screen = [rgb(0.26, 0.58, 1.00), rgb(0.12, 0.30, 0.86)]
    withShadow(alpha: 0.35, blur: 30, dy: -10) {
        rgb(0.80, 0.81, 0.84).setFill()
        NSBezierPath(rect: NSRect(x: front.midX - 30, y: 266, width: 60, height: 80)).fill()
        NSBezierPath(roundedRect: NSRect(x: front.midX - 104, y: 250, width: 208, height: 26), xRadius: 13, yRadius: 13).fill()
        display(front, bezel: bezel, screen: screen)
    }
    display(front, bezel: bezel, screen: screen)
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = points * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: 1024, height: 1024)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(name))
    }
}
