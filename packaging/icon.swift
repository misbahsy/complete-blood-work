import AppKit

// Usage: swift icon.swift OUTPUT.png
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext

func color(_ r: Int, _ g: Int, _ b: Int) -> CGColor {
    CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
}
let red = color(220, 31, 58)
let bone = color(244, 242, 238)

// Tile, on the macOS icon grid (824px inside 1024px)
ctx.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                   cornerWidth: 186, cornerHeight: 186, transform: nil))
ctx.setFillColor(color(14, 13, 13))
ctx.fillPath()

// Drop and pulse, slightly inset in the tile (origin is bottom left)
ctx.translateBy(x: 512, y: 512)
ctx.scaleBy(x: 0.92, y: 0.92)
ctx.translateBy(x: -512, y: -512)
let drop = CGMutablePath()
drop.move(to: CGPoint(x: 512, y: 832))
drop.addCurve(to: CGPoint(x: 758, y: 432),
              control1: CGPoint(x: 572, y: 724), control2: CGPoint(x: 758, y: 580))
drop.addArc(center: CGPoint(x: 512, y: 432), radius: 246,
            startAngle: 0, endAngle: .pi, clockwise: true)
drop.addCurve(to: CGPoint(x: 512, y: 832),
              control1: CGPoint(x: 266, y: 580), control2: CGPoint(x: 452, y: 724))
drop.closeSubpath()
ctx.addPath(drop)
ctx.setFillColor(red)
ctx.fillPath()

// Pulse line
ctx.addLines(between: [
    CGPoint(x: 334, y: 420), CGPoint(x: 424, y: 420), CGPoint(x: 476, y: 522),
    CGPoint(x: 548, y: 322), CGPoint(x: 600, y: 420), CGPoint(x: 690, y: 420),
])
ctx.setStrokeColor(bone)
ctx.setLineWidth(54)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.strokePath()

try rep.representation(using: .png, properties: [:])!
    .write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
