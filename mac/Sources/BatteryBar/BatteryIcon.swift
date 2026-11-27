import AppKit

/// Draws a menu bar battery that matches the macOS one: faint outline + nub,
/// solid fill proportional to the level, bolt cut-out when on power.
/// It's a template image, so macOS tints it for light/dark menu bars.
enum BatteryIcon {
    static func image(percent: Int?, charging: Bool, lowPower: Bool = false, awake: Bool = false) -> NSImage {
        batteryImage(percent: percent, charging: charging, lowPower: lowPower, awake: awake)
    }

    /// Lightning bolt centered on `c`, the system icon's proportions.
    private static func bolt(at c: NSPoint, scale k: CGFloat = 1) -> NSBezierPath {
        let path = NSBezierPath()
        let pts: [(CGFloat, CGFloat)] = [(1.3, 4.3), (-2.9, -0.5), (-0.2, -0.5), (-1.3, -4.3), (2.9, 0.7), (0.2, 0.7)]
        for (i, p) in pts.enumerated() {
            let pt = NSPoint(x: c.x + p.0 * k, y: c.y + p.1 * k)
            i == 0 ? path.move(to: pt) : path.line(to: pt)
        }
        path.close()
        return path
    }

    /// A tiny mug on a saucer, centered on `c`: reads as "caffeinated" at menu bar size.
    private static func cup(at c: NSPoint) -> NSBezierPath {
        let path = NSBezierPath()
                // Mug: flat top, rounded bottom.
        let mug = NSBezierPath()
        let left = c.x - 3.2, right = c.x + 1.4, top = c.y + 2.6, bottom = c.y - 2.0, r: CGFloat = 1.5
        mug.move(to: NSPoint(x: left, y: top))
        mug.line(to: NSPoint(x: right, y: top))
        mug.line(to: NSPoint(x: right, y: bottom + r))
        mug.appendArc(withCenter: NSPoint(x: right - r, y: bottom + r), radius: r, startAngle: 0, endAngle: 270, clockwise: true)
        mug.line(to: NSPoint(x: left + r, y: bottom))
        mug.appendArc(withCenter: NSPoint(x: left + r, y: bottom + r), radius: r, startAngle: 270, endAngle: 180, clockwise: true)
        mug.close()
        path.append(mug)
        // Handle: an open loop on the right, as a filled outline so it can be cut out.
        let handle = CGMutablePath()
        handle.addArc(center: CGPoint(x: right, y: c.y + 0.8), radius: 1.35,
                      startAngle: .pi / 2, endAngle: -.pi / 2, clockwise: true)
        path.append(NSBezierPath(cgPath: handle.copy(strokingWithWidth: 1.1, lineCap: .butt, lineJoin: .round, miterLimit: 4)))
        // Saucer.
        path.append(NSBezierPath(roundedRect: NSRect(x: c.x - 4.0, y: c.y - 3.4, width: 6.4, height: 0.9), xRadius: 0.45, yRadius: 0.45))
        return path
    }

    private static func batteryImage(percent: Int?, charging: Bool, lowPower: Bool, awake: Bool) -> NSImage {
        let size = NSSize(width: 27, height: 13)
        let image = NSImage(size: size, flipped: false) { _ in
            let body = NSRect(x: 0.5, y: 0.5, width: 23.5, height: 12)
            let outline = NSBezierPath(roundedRect: body, xRadius: 3.8, yRadius: 3.8)
            outline.lineWidth = 1
            // In Low Power Mode the icon is drawn in real colors (yellow fill), so the
            // outline follows the menu bar's label color instead of template tinting.
            let ink: NSColor = lowPower ? .labelColor : .black
            ink.withAlphaComponent(0.4).setStroke()
            outline.stroke()

            let nub = NSBezierPath(
                roundedRect: NSRect(x: body.maxX + 1.2, y: 4.3, width: 1.6, height: 4.4),
                xRadius: 0.8, yRadius: 0.8
            )
            ink.withAlphaComponent(0.4).setFill()
            nub.fill()

            let inner = body.insetBy(dx: 2, dy: 2)
            let level = CGFloat(min(max(percent ?? 100, 0), 100)) / 100
            let fillRect = NSRect(x: inner.minX, y: inner.minY, width: max(2, inner.width * level), height: inner.height)
            (lowPower ? NSColor.systemYellow : NSColor.black).setFill()
            NSBezierPath(roundedRect: fillRect, xRadius: 2, yRadius: 2).fill()

            // Glyphs inside the body: bolt when on power, mug when Stay Awake is on, both side by side.
            let cx = body.midX, cy = body.midY
            var glyphs: [NSBezierPath] = []
            switch (charging, awake) {
            case (true, true):
                glyphs = [cup(at: NSPoint(x: cx - 3.4, y: cy)), bolt(at: NSPoint(x: cx + 4.4, y: cy), scale: 0.92)]
            case (true, false):
                glyphs = [bolt(at: NSPoint(x: cx, y: cy))]
            case (false, true):
                glyphs = [cup(at: NSPoint(x: cx + 0.4, y: cy))]
            default:
                break
            }
            if awake {
                // Inverse glyphs: cut out of the fill, solid ink over the empty part. Crisp at
                // any level, with or without the bolt.
                let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: 2, yRadius: 2)
                NSGraphicsContext.saveGraphicsState()
                fillPath.addClip()
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                glyphs.forEach { $0.fill() }
                NSGraphicsContext.restoreGraphicsState()

                NSGraphicsContext.saveGraphicsState()
                let outside = NSBezierPath(rect: NSRect(origin: .zero, size: size))
                outside.append(fillPath)
                outside.windingRule = .evenOdd
                outside.addClip()
                ink.setFill()
                glyphs.forEach { $0.fill() }
                NSGraphicsContext.restoreGraphicsState()
            } else if !glyphs.isEmpty {
                // Charging only: the system look, a thin gap cut around the bolt inside the body.
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: inner, xRadius: 2, yRadius: 2).addClip()
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                for g in glyphs {
                    g.lineWidth = 1.6
                    g.stroke()
                }
                NSGraphicsContext.restoreGraphicsState()
                ink.setFill()
                glyphs.forEach { $0.fill() }
            }
            return true
        }
        image.isTemplate = !lowPower
        return image
    }
}
