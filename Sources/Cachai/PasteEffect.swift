import AppKit
import QuartzCore

/// The shimmer pass: right after a paste, one pass of light runs through the letters of the new text,
/// with a hint of Cachai red at its edge. Cachai can't touch another app's text, so it finds the
/// text in a screenshot of the window (ScreenText), works out which pixels are letters, and draws the
/// light over those pixels only, in a transparent click-through window.
enum PasteEffect {
    private static var panel: NSPanel?
    /// Test mode (CACHAI_FX_TEST): log each step to stderr.
    static var debug = false
    /// Each step also goes to Application Support/Cachai/effect.log (last ~200 lines), to see why an
    /// animation didn't play in some app.
    private static func log(_ m: String) {
        if debug { FileHandle.standardError.write(Data("fx: \(m)\n".utf8)) }
        let url = Store.dir.appendingPathComponent("effect.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        lines.append("[\(stamp)] \(m)")
        try? lines.suffix(200).joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// Call just after the paste.
    /// `from`: the red dot in the bar; a dot flies from there to the text before the shimmer.
    static func play(pid: pid_t, text: String, from: NSPoint? = nil) {
        guard Store.loadConfig().pasteAnimation,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { log("off or reduce motion"); return }
        // Give the app a moment to draw the pasted text.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            Task.detached(priority: .userInitiated) {
                let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
                log("paste in \(appName): \"\(text.prefix(60))\"")
                // Some apps (WhatsApp) draw pasted text a little later: look again, up to 3 times.
                var snapshot: ScreenText.Snapshot?
                var found: ScreenText.Match?
                for attempt in 1...3 {
                    guard let snap = await ScreenText.windowSnapshot(pid: pid, accurate: true) else { log("no capture"); return }
                    snapshot = snap
                    log("attempt \(attempt): window \(Int(snap.bounds.width))x\(Int(snap.bounds.height)) at \(Int(snap.bounds.minX)),\(Int(snap.bounds.minY))")
                    found = ScreenText.find(text, in: snap.lines)
                    if let f = found, f.coverage >= 0.5 { break }
                    log("no match in \(snap.lines.count) lines; bottom lines: " + snap.lines.sorted { $0.rect.minY < $1.rect.minY }.prefix(4).map(\.text).joined(separator: " | "))
                    try? await Task.sleep(nanoseconds: 350_000_000)
                }
                guard let snap = snapshot, let match = found, match.coverage >= 0.5 else { return }
                log("match \(match.coverage) at \(match.rect): \"\(match.text)\"")
                let rect = match.rect.insetBy(dx: -3, dy: -3)
                let (mask, lightBackground) = letterMask(of: rect, in: snap)
                log("mask \(mask != nil), light background \(lightBackground)")
                await MainActor.run { animate(onto: rect, mask: mask, light: lightBackground, from: from) }
            }
        }
    }

    // MARK: letters

    /// An alpha mask of the letters in `rect` (Cocoa screen coordinates): pixels that differ from the
    /// background (the median of the rectangle's edge) are opaque, the background is clear.
    /// Also says whether the background is light (white text-light would make dark letters vanish).
    private static func letterMask(of rect: NSRect, in snap: ScreenText.Snapshot) -> (CGImage?, Bool) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let sx = CGFloat(snap.image.width) / snap.bounds.width
        let sy = CGFloat(snap.image.height) / snap.bounds.height
        let topY = primaryHeight - rect.maxY
        let crop = CGRect(x: (rect.minX - snap.bounds.minX) * sx, y: (topY - snap.bounds.minY) * sy,
                          width: rect.width * sx, height: rect.height * sy).integral
        guard crop.width > 2, crop.height > 2, let cut = snap.image.cropping(to: crop) else { return (nil, false) }
        let w = cut.width, h = cut.height
        var gray = [UInt8](repeating: 0, count: w * h)
        guard let gctx = CGContext(data: &gray, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return (nil, false) }
        gctx.draw(cut, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Background: the median brightness around the edge of the crop.
        var edge: [UInt8] = []
        for x in 0..<w { edge.append(gray[x]); edge.append(gray[(h - 1) * w + x]) }
        for y in 0..<h { edge.append(gray[y * w]); edge.append(gray[y * w + w - 1]) }
        edge.sort()
        let bg = Int(edge[edge.count / 2])
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            let diff = abs(Int(gray[i]) - bg)
            rgba[i * 4 + 3] = UInt8(max(0, min(255, (diff - 18) * 255 / 70)))
        }
        guard let mctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                   space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return (nil, bg > 140) }
        return (mctx.makeImage(), bg > 140)
    }

    // MARK: animation

    private static func animate(onto target: NSRect, mask: CGImage?, light: Bool, from: NSPoint? = nil) {
        log("animate onto \(target), mask \(mask != nil)")
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(target) }) ?? NSScreen.main else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.setFrame(screen.frame, display: false)
        guard let root = panel.contentView?.layer else { return }
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        panel.orderFrontRegardless()

        let t = target.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        let red = NSColor(red: 0.92, green: 0.30, blue: 0.24, alpha: 1)

        // The text area, clipped to the letters.
        let host = CALayer()
        host.frame = t
        host.masksToBounds = true
        if let mask {
            let m = CALayer()
            m.frame = host.bounds
            m.contents = mask
            m.contentsGravity = .resize
            host.mask = m
        }
        root.addSublayer(host)

        // One band of light, white with a red trailing edge, sweeping left to right.
        let bandWidth = max(min(t.width * 0.35, 260), 60)
        let band = CAGradientLayer()
        band.frame = CGRect(x: -bandWidth, y: 0, width: bandWidth, height: t.height)
        // Dark backgrounds: a red edge and a white peak. Light backgrounds: white would make the
        // letters vanish, so the peak is a deeper red instead.
        let peak = light ? NSColor(red: 0.72, green: 0.12, blue: 0.08, alpha: 1) : NSColor.white
        band.colors = [NSColor.clear.cgColor, red.withAlphaComponent(0.95).cgColor,
                       peak.cgColor, NSColor.clear.cgColor]
        band.locations = [0, 0.38, 0.6, 1]
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.opacity = mask == nil ? 0.35 : 1   // without a letter mask, keep it faint
        host.addSublayer(band)

        let duration = min(0.45 + Double(t.width) / 1800, 0.9)   // longer text, slightly longer pass
        CATransaction.begin()
        CATransaction.setCompletionBlock {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                root.sublayers?.forEach { $0.removeFromSuperlayer() }
                panel.orderOut(nil)
            }
        }
        // The handoff: the bar's red dot arcs down to the start of the text, with a short trail,
        // and ripples where it lands. The shimmer starts when it touches down.
        var shimmerDelay: CFTimeInterval = 0
        if let from, screen.frame.contains(from) {
            let start = CGPoint(x: from.x - screen.frame.minX, y: from.y - screen.frame.minY)
            let land = CGPoint(x: t.minX + 6, y: t.midY)
            let path = CGMutablePath()
            path.move(to: start)
            path.addCurve(to: land,
                          control1: CGPoint(x: start.x - 30, y: start.y - (start.y - land.y) * 0.45),
                          control2: CGPoint(x: land.x + 60, y: land.y + (start.y - land.y) * 0.25))
            let flight: CFTimeInterval = 0.34
            let now = CACurrentMediaTime()
            let pacing = CAMediaTimingFunction(controlPoints: 0.5, 0, 0.6, 1)
            // The tail: a short stretch of the curve that slides along just behind the head.
            let tail = CAShapeLayer()
            tail.path = path
            tail.fillColor = nil
            tail.strokeColor = red.withAlphaComponent(0.55).cgColor
            tail.lineWidth = 3
            tail.lineCap = .round
            tail.shadowColor = red.cgColor
            tail.shadowRadius = 4
            tail.shadowOpacity = 0.7
            tail.shadowOffset = .zero
            tail.strokeStart = 0
            tail.strokeEnd = 0
            root.addSublayer(tail)
            let head = CABasicAnimation(keyPath: "strokeEnd")
            head.fromValue = 0
            head.toValue = 1
            let back = CABasicAnimation(keyPath: "strokeStart")
            back.fromValue = -0.18
            back.toValue = 1
            let tailGroup = CAAnimationGroup()
            tailGroup.animations = [head, back]
            tailGroup.duration = flight
            tailGroup.timingFunction = pacing
            tailGroup.beginTime = now
            tailGroup.fillMode = .forwards
            tailGroup.isRemovedOnCompletion = false
            tail.add(tailGroup, forKey: "tail")
            // The head: the red dot itself, paced along the same curve.
            let dot = CALayer()
            dot.bounds = CGRect(x: 0, y: 0, width: 9, height: 9)
            dot.cornerRadius = 4.5
            dot.backgroundColor = red.cgColor
            dot.shadowColor = red.cgColor
            dot.shadowRadius = 6
            dot.shadowOpacity = 0.9
            dot.shadowOffset = .zero
            dot.position = start
            dot.opacity = 0
            root.addSublayer(dot)
            let move = CAKeyframeAnimation(keyPath: "position")
            move.path = path
            move.calculationMode = .paced       // same speed along the curve as the tail
            move.duration = flight
            move.timingFunction = pacing
            move.beginTime = now
            move.fillMode = .both
            move.isRemovedOnCompletion = false
            dot.add(move, forKey: "move")
            let show = CAKeyframeAnimation(keyPath: "opacity")
            show.values = [1, 1, 0]
            show.keyTimes = [0, 0.9, 1]
            show.duration = flight + 0.06
            show.beginTime = now
            show.fillMode = .forwards
            show.isRemovedOnCompletion = false
            dot.add(show, forKey: "show")
            let ring = CALayer()
            ring.bounds = CGRect(x: 0, y: 0, width: 26, height: 26)
            ring.cornerRadius = 13
            ring.borderColor = red.withAlphaComponent(0.8).cgColor
            ring.borderWidth = 1.5
            ring.position = CGPoint(x: land.x, y: land.y)
            ring.opacity = 0
            root.addSublayer(ring)
            let ripple = CAAnimationGroup()
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 0.3
            grow.toValue = 1.6
            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = 1
            fadeOut.toValue = 0
            ripple.animations = [grow, fadeOut]
            ripple.duration = 0.4
            ripple.beginTime = now + flight
            ripple.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ring.add(ripple, forKey: "ripple")
            shimmerDelay = flight
        }

        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.beginTime = CACurrentMediaTime() + shimmerDelay
        sweep.fromValue = -bandWidth / 2
        sweep.toValue = t.width + bandWidth / 2
        sweep.duration = duration
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sweep.fillMode = .both
        sweep.isRemovedOnCompletion = false
        band.add(sweep, forKey: "sweep")
        // Keeps the transaction (and the window) alive until the dot and the shimmer have played.
        let keepAlive = CABasicAnimation(keyPath: "opacity")
        keepAlive.fromValue = 1
        keepAlive.toValue = 1
        keepAlive.duration = shimmerDelay + duration + 0.1
        root.add(keepAlive, forKey: "keepAlive")
        CATransaction.commit()
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let view = NSView()
        view.wantsLayer = true
        panel.contentView = view
        return panel
    }
}
