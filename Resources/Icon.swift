import AppKit

// The strokes use the geometry and colors in the service's masthead.
let path = URL(fileURLWithPath: CommandLine.arguments[1])
let images = path.deletingLastPathComponent().appendingPathComponent("Audio2TXT.iconset")
try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: images) }

let strokes: [(x: CGFloat, height: CGFloat, slant: CGFloat)] = [21.0, 15, 9].enumerated().map { index, height in
    (CGFloat(index * 7), height, height * 0.404)
}
let strokeWidth: CGFloat = 4
// The diagonal ends extend past the left edges of the strokes. Center the
// full painted bounds so every raster size has matching opposite margins.
let markWidth = strokes.map { $0.x + $0.slant + strokeWidth }.max()!
let markHeight = strokes.map(\.height).max()!
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let n = CGFloat(size * scale)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(n), pixelsHigh: Int(n),
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor(calibratedRed: 0.99, green: 0.97, blue: 0.94, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: n * 0.075, y: n * 0.075, width: n * 0.85, height: n * 0.85),
                     xRadius: n * 0.19, yRadius: n * 0.19).fill()
        let unit = n / 36
        let left = (n - markWidth * unit) / 2
        let bottom = (n - markHeight * unit) / 2
        for (i, stroke) in strokes.enumerated() {
            let x = left + stroke.x * unit
            let y = bottom
            let dx = stroke.slant * unit
            let top = y + stroke.height * unit
            let bar = NSBezierPath()
            bar.move(to: NSPoint(x: x, y: y))
            bar.line(to: NSPoint(x: x + strokeWidth * unit, y: y))
            bar.line(to: NSPoint(x: x + dx + strokeWidth * unit, y: top))
            bar.line(to: NSPoint(x: x + dx, y: top))
            bar.close()
            let color = i == 0 ? 0x202623 : 0xe86438
            NSColor(srgbRed: CGFloat(color >> 16) / 255, green: CGFloat((color >> 8) & 255) / 255,
                    blue: CGFloat(color & 255) / 255, alpha: 1).setFill()
            bar.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        try bitmap.representation(using: .png, properties: [:])!.write(to:
            images.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", images.path, "-o", path.path]
try tool.run()
tool.waitUntilExit()
if tool.terminationStatus != 0 { exit(tool.terminationStatus) }
