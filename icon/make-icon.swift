import AppKit

// Draws the app icon (1024 x 1024 PNG). Usage: swift icon/make-icon.swift <out.png>
// icon/build-icon.sh turns that picture into AppIcon.icns.

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let side = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: side, height: side)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(deviceRed: r, green: g, blue: b, alpha: a)
}

// The tile: the standard macOS icon shape (824 pt rounded square with a soft shadow).
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: rgb(0, 0, 0, 0.45).cgColor)
rgb(0.13, 0.13, 0.14).setFill()
shape.fill()
ctx.restoreGState()
NSGradient(starting: rgb(0.24, 0.24, 0.26), ending: rgb(0.12, 0.12, 0.13))!.draw(in: shape, angle: -90)
rgb(1, 1, 1, 0.10).setStroke()
shape.lineWidth = 4
shape.stroke()

// "CC"
let base = NSFont.systemFont(ofSize: 250, weight: .heavy)
let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 250) } ?? base
NSAttributedString(string: "CC", attributes: [.font: font, .foregroundColor: rgb(1, 1, 1, 0.96), .kern: 4])
    .draw(at: NSPoint(x: 208, y: 590))

// Three usage bars: weekly (orange), per-model (lavender), session (teal).
let bars: [(y: CGFloat, fill: CGFloat, color: NSColor)] = [
    (455, 0.74, rgb(0.93, 0.58, 0.42)),
    (325, 0.46, rgb(0.66, 0.64, 0.96)),
    (195, 0.24, rgb(0.45, 0.78, 0.75)),
]
for bar in bars {
    let track = NSRect(x: 220, y: bar.y, width: 584, height: 80)
    rgb(1, 1, 1, 0.14).setFill()
    NSBezierPath(roundedRect: track, xRadius: 40, yRadius: 40).fill()
    bar.color.setFill()
    var filled = track
    filled.size.width = track.width * bar.fill
    NSBezierPath(roundedRect: filled, xRadius: 40, yRadius: 40).fill()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
