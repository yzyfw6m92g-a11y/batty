// Generates AppIcon.icns: matte black squircle with an off-white battery.
// Run: swift tools/make-icon.swift  (from the BatteryBar folder)
import AppKit

func drawIcon(size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = size / 1024

    // macOS icon grid: 824pt rounded square centred in 1024.
    let tile = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let squircle = NSBezierPath(roundedRect: tile, xRadius: 185 * s, yRadius: 185 * s)
    NSColor(red: 0.04, green: 0.04, blue: 0.043, alpha: 1).setFill()
    squircle.fill()
    NSColor.white.withAlphaComponent(0.07).setStroke()
    squircle.lineWidth = 3 * s
    squircle.stroke()

    let offWhite = NSColor(red: 0.957, green: 0.957, blue: 0.94, alpha: 1)
    let body = NSRect(x: 262 * s, y: 412 * s, width: 460 * s, height: 220 * s)
    let outline = NSBezierPath(roundedRect: body, xRadius: 62 * s, yRadius: 62 * s)
    outline.lineWidth = 22 * s
    offWhite.withAlphaComponent(0.45).setStroke()
    outline.stroke()

    offWhite.withAlphaComponent(0.45).setFill()
    NSBezierPath(roundedRect: NSRect(x: body.maxX + 26 * s, y: body.midY - 42 * s, width: 30 * s, height: 84 * s),
                 xRadius: 15 * s, yRadius: 15 * s).fill()

    let inner = body.insetBy(dx: 38 * s, dy: 38 * s)
    offWhite.setFill()
    NSBezierPath(roundedRect: NSRect(x: inner.minX, y: inner.minY, width: inner.width * 0.72, height: inner.height),
                 xRadius: 26 * s, yRadius: 26 * s).fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let fm = FileManager.default
let iconset = "AppIcon.iconset"
try? fm.removeItem(atPath: iconset)
try! fm.createDirectory(atPath: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = CGFloat(base * scale)
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        let png = drawIcon(size: px).representation(using: .png, properties: [:])!
        try! png.write(to: URL(fileURLWithPath: "\(iconset)/\(name)"))
    }
}
try! drawIcon(size: 1024).representation(using: .png, properties: [:])!
    .write(to: URL(fileURLWithPath: "../previews/app-icon.png"))
print("iconset written")
