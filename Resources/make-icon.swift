// Draws the app icon. Run: swift Resources/make-icon.swift <output folder>.iconset
import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let pixels = points * scale
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let unit = CGFloat(pixels) / 100
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: NSRect(x: x * unit, y: y * unit, width: w * unit, height: h * unit), xRadius: r * unit, yRadius: r * unit)
    }
    NSGradient(starting: NSColor(red: 0.10, green: 0.45, blue: 0.95, alpha: 1),
               ending: NSColor(red: 0.20, green: 0.75, blue: 0.95, alpha: 1))!.draw(in: box(10, 10, 80, 80, 18), angle: 90)
    NSColor.white.setFill()
    for x in stride(from: CGFloat(28), through: 68, by: 10) { box(x, 29, 4, 9, 1).fill() }
    box(20, 38, 60, 28, 4).fill()
    NSColor(red: 0.12, green: 0.50, blue: 0.95, alpha: 1).setFill()
    for x in [CGFloat(26), 43, 60] { box(x, 45, 14, 14, 2).fill() }
    try rep.representation(using: .png, properties: [:])!
        .write(to: folder.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
}
