// Draws the app icon and writes the macOS AppIcon asset catalog.
// Run from the repo root: swift scripts/make-icon.swift
// Shapes are drawn by hand (no SF Symbols or fonts), so the icon has no third-party license terms.
import AppKit

let out = URL(fileURLWithPath: "app/Sources/Shared/Assets.xcassets/AppIcon.appiconset")

func color(_ hex: UInt32) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: 1)
}

/// fullBleed draws the iOS variant: an opaque square with no margin or shadow, because iOS adds its own mask.
func drawIcon(fullBleed: Bool = false) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let dark = color(0x3A3FD9)

    if fullBleed {
        // Scale the 824 pt macOS tile up to fill the whole canvas.
        let s = 1024.0 / 824.0
        ctx.translateBy(x: -100 * s, y: -100 * s)
        ctx.scaleBy(x: s, y: s)
    }

    // Rounded tile on the standard macOS icon grid: 824 pt inside a 1024 pt canvas.
    let radius: CGFloat = fullBleed ? 0 : 185
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    if !fullBleed {
        ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: CGColor(gray: 0, alpha: 0.35))
    }
    ctx.addPath(tile)
    ctx.setFillColor(dark)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [color(0x6E8BFF), dark] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    ctx.restoreGState()

    // Speech bubble with a tail at the lower left.
    ctx.setFillColor(.white)
    ctx.addPath(CGPath(roundedRect: CGRect(x: 220, y: 330, width: 584, height: 420),
                       cornerWidth: 120, cornerHeight: 120, transform: nil))
    ctx.fillPath()
    ctx.move(to: CGPoint(x: 310, y: 380))
    ctx.addLine(to: CGPoint(x: 270, y: 240))
    ctx.addLine(to: CGPoint(x: 450, y: 345))
    ctx.closePath()
    ctx.fillPath()

    // Question mark: an arc, a short stem, and a dot.
    ctx.setStrokeColor(dark)
    ctx.setFillColor(dark)
    ctx.setLineWidth(64)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.addArc(center: CGPoint(x: 512, y: 612), radius: 82, startAngle: .pi * 0.95, endAngle: -.pi / 3, clockwise: true)
    ctx.addLine(to: CGPoint(x: 512, y: 515))
    ctx.addLine(to: CGPoint(x: 512, y: 482))
    ctx.strokePath()
    ctx.fillEllipse(in: CGRect(x: 512 - 38, y: 392 - 38, width: 76, height: 76))

    NSGraphicsContext.current = nil
    return rep
}

func resized(_ rep: NSBitmapImageRep, _ px: Int) -> Data {
    let small = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                 bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: small)
    NSGraphicsContext.current!.imageInterpolation = .high
    rep.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.current = nil
    return small.representation(using: .png, properties: [:])!
}

let icon = drawIcon()
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
var images: [[String: String]] = []
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(pt)x\(pt)@\(scale)x.png"
        try resized(icon, pt * scale).write(to: out.appendingPathComponent(name))
        images.append(["idiom": "mac", "size": "\(pt)x\(pt)", "scale": "\(scale)x", "filename": name])
    }
}
try resized(drawIcon(fullBleed: true), 1024).write(to: out.appendingPathComponent("icon_ios_1024.png"))
images.append(["idiom": "universal", "platform": "ios", "size": "1024x1024", "filename": "icon_ios_1024.png"])
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: out.appendingPathComponent("Contents.json"))
try JSONSerialization.data(withJSONObject: ["info": ["author": "xcode", "version": 1]], options: .prettyPrinted)
    .write(to: out.deletingLastPathComponent().appendingPathComponent("Contents.json"))
print("Wrote \(out.path)")
