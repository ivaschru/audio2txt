import CoreGraphics
import Foundation
import ImageIO

// Reuse the Mac masthead proportions. The App Store image is opaque because
// iOS applies the icon mask itself, including on the home screen.
let size = 1024
let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
context.setFillColor(red: 0.99, green: 0.97, blue: 0.94, alpha: 1)
context.fill(CGRect(x: 0, y: 0, width: size, height: size))

let heights: [CGFloat] = [21, 15, 9]
let unit = CGFloat(size) / 40
let width: CGFloat = 4
let slant: CGFloat = 0.404
let markWidth = heights.enumerated().map { CGFloat($0.offset) * 7 + $0.element * slant + width }.max()!
let left = (CGFloat(size) - markWidth * unit) / 2
let bottom = (CGFloat(size) - heights[0] * unit) / 2
for (index, height) in heights.enumerated() {
    let x = left + CGFloat(index) * 7 * unit
    let top = bottom + height * unit
    let dx = height * slant * unit
    let bar = CGMutablePath()
    bar.move(to: CGPoint(x: x, y: bottom))
    bar.addLine(to: CGPoint(x: x + width * unit, y: bottom))
    bar.addLine(to: CGPoint(x: x + dx + width * unit, y: top))
    bar.addLine(to: CGPoint(x: x + dx, y: top))
    bar.closeSubpath()
    let color = index == 0 ? 0x202623 : 0xe86438
    context.setFillColor(red: CGFloat(color >> 16) / 255, green: CGFloat((color >> 8) & 255) / 255,
            blue: CGFloat(color & 255) / 255, alpha: 1)
    context.addPath(bar)
    context.fillPath()
}
let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL,
                                                  "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(destination, context.makeImage()!, nil)
precondition(CGImageDestinationFinalize(destination))
