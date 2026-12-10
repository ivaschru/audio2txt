import AppKit

// The center points match Finder's .DS_Store coordinates in installer-layout.py.
// Finder draws the live icons and labels on top of this background.
let width = 596
let height = 306
let leftCenter: CGFloat = 151
let rightCenter: CGFloat = 445

func color(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
}

func rect(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
    CGRect(x: x, y: CGFloat(height) - top - h, width: w, height: h)
}

func render(scale: Int, to destination: URL) throws {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: width * scale, height: height * scale, bitsPerComponent: 8,
                        bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = ns

    let gradient = CGGradient(colorsSpace: space, colors: [color(0xfdfaf6).cgColor, color(0xf2e9df).cgColor] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: height), end: CGPoint(x: width, y: 0), options: [])

    for center in [leftCenter, rightCenter] {
        let surface = NSBezierPath(roundedRect: rect(center - 84, 99, 168, 160), xRadius: 22, yRadius: 22)
        color(0xfffcf8).setFill()
        surface.fill()
        color(0xe4d7ca).setStroke()
        surface.lineWidth = 1
        surface.stroke()
    }

    let alignment = NSMutableParagraphStyle()
    alignment.alignment = .center
    let instructions = "Перетащите Audio2TXT в папку справа" as NSString
    instructions.draw(in: rect(30, 42, CGFloat(width - 60), 38), withAttributes: [
        .font: NSFont.systemFont(ofSize: 22, weight: .semibold),
        .foregroundColor: color(0x282522),
        .paragraphStyle: alignment,
    ])

    let arrow = NSBezierPath()
    let arrowY = CGFloat(height) - 168
    arrow.move(to: NSPoint(x: 267, y: arrowY))
    arrow.line(to: NSPoint(x: 329, y: arrowY))
    arrow.move(to: NSPoint(x: 318, y: arrowY + 11))
    arrow.line(to: NSPoint(x: 329, y: arrowY))
    arrow.line(to: NSPoint(x: 318, y: arrowY - 11))
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.lineWidth = 3
    color(0xa43d1d).setStroke()
    arrow.stroke()

    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    rep.size = NSSize(width: width, height: height)
    try rep.representation(using: .png, properties: [:])!.write(to: destination)
}

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try render(scale: 1, to: directory.appendingPathComponent("background.png"))
try render(scale: 2, to: directory.appendingPathComponent("background@2x.png"))
