import AppKit

/// The Cachai mark (direction A, "Catch"): a C catching three sound bars, on a 24 pt grid.
/// Drawn in code so the menu bar gets a crisp template image at any scale.
enum Glyph {
    /// Template (no color): macOS tints it black or white to match the menu bar.
    /// The three bars as (x, top, bottom). `levels` (0...1 each) animates them around the centre line;
    /// nil gives the logo's resting shape.
    static func bars(_ levels: [CGFloat]?) -> [(CGFloat, CGFloat, CGFloat)] {
        let xs: [CGFloat] = [10, 13, 16]
        guard let levels, levels.count == 3 else { return [(10, 10, 14), (13, 7.8, 16.2), (16, 10.3, 13.7)] }
        let minHalf: [CGFloat] = [0.9, 1.2, 0.9]
        let maxHalf: [CGFloat] = [3.6, 5.2, 3.2]   // stays inside the C
        return (0..<3).map { i in
            let l = min(max(levels[i], 0), 1)
            let half = minHalf[i] + (maxHalf[i] - minHalf[i]) * l
            return (xs[i], 12 - half, 12 + half)
        }
    }

    /// `barAlpha` fades only the three bars (breathing in silence); the C stays solid.
    static func menuBar(color: NSColor? = nil, alpha: CGFloat = 1, levels: [CGFloat]? = nil,
                        barAlpha: CGFloat = 1) -> NSImage {
        let size: CGFloat = 18
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let s = rect.width / 24
            NSGraphicsContext.current?.cgContext.scaleBy(x: s, y: s)
            (color ?? .black).withAlphaComponent(alpha).setStroke()

            // SVG: M18.5 6.8 A8 8 0 1 0 18.5 17.2, the long way round the left side.
            let arc = NSBezierPath()
            arc.appendArc(withCenter: NSPoint(x: 12, y: 12), radius: 8,
                          startAngle: -38.66, endAngle: 38.66, clockwise: true)
            let barPath = NSBezierPath()
            for (x, top, bottom) in bars(levels) {
                barPath.move(to: NSPoint(x: x, y: top))
                barPath.line(to: NSPoint(x: x, y: bottom))
            }
            for path in [arc, barPath] {
                if path === barPath { (color ?? .black).withAlphaComponent(alpha * barAlpha).setStroke() }
                path.lineWidth = 2.1
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.stroke()
            }
            return true
        }
        image.isTemplate = color == nil
        return image
    }

    /// The app icon: red rounded tile on a transparent 1024 canvas (macOS icon grid), white glyph.
    /// The app icon with live bars, for the Dock tile while recording.
    static func appIcon(levels: [CGFloat]?, barAlpha: CGFloat = 1) -> NSImage {
        NSImage(size: NSSize(width: 256, height: 256), flipped: true) { rect in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            cg.scaleBy(x: rect.width / 1024, y: rect.height / 1024)
            drawAppIcon(levels: levels, barAlpha: barAlpha)
            return true
        }
    }

    /// Draws the icon on a 1024 canvas, y down.
    private static func drawAppIcon(levels: [CGFloat]?, barAlpha: CGFloat = 1) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        NSColor(red: 0.835, green: 0.169, blue: 0.118, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185).fill()
        cg.saveGState()
        cg.translateBy(x: 512, y: 512)
        cg.scaleBy(x: 30, y: 30)
        cg.translateBy(x: -12, y: -12)
        NSColor.white.setStroke()
        let arc = NSBezierPath()
        arc.appendArc(withCenter: NSPoint(x: 12, y: 12), radius: 8, startAngle: -38.66, endAngle: 38.66, clockwise: true)
        let barPath = NSBezierPath()
        for (x, top, bottom) in bars(levels) {
            barPath.move(to: NSPoint(x: x, y: top))
            barPath.line(to: NSPoint(x: x, y: bottom))
        }
        for path in [arc, barPath] {
            if path === barPath { NSColor.white.withAlphaComponent(barAlpha).setStroke() }
            path.lineWidth = 2.1
            path.lineCapStyle = .round
            path.stroke()
        }
        cg.restoreGState()
    }

    static func appIconPNG(pixels: Int) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = ctx
        let k = CGFloat(pixels) / 1024
        let cg = ctx.cgContext
        cg.clear(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        cg.scaleBy(x: k, y: k)
        // Flip to SVG-style coordinates (y down) so the glyph matches the 24 pt drawing.
        cg.translateBy(x: 0, y: 1024)
        cg.scaleBy(x: 1, y: -1)
        drawAppIcon(levels: nil)
        return rep.representation(using: .png, properties: [:])
    }
}
