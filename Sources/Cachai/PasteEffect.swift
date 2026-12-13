import AppKit
import ApplicationServices
import QuartzCore

/// "A force from heaven": right after a paste, a column of light drops from the top of the screen
/// onto the new text, the text glows and a sheen sweeps across it, and a few sparks fly off.
/// Drawn in a transparent, click-through window over the screen; nothing touches the other app.
enum PasteEffect {
    private static var panel: NSPanel?

    /// Call just after the paste. `length` is the pasted text's length in UTF-16 units.
    static func play(pid: pid_t, length: Int) {
        guard Store.loadConfig().pasteAnimation,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // Give the app a moment to insert the text and move its caret.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            guard let target = insertedTextRect(pid: pid, length: length) else { return }
            animate(onto: target)
        }
    }

    // MARK: where the text landed

    private static let terminals: Set<String> = [
        "com.cmuxterm.app", "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable", "net.kovidgoyal.kitty", "io.alacritty",
    ]

    /// The pasted text's rectangle in Cocoa screen coordinates (origin bottom-left), from Accessibility.
    private static func insertedTextRect(pid: pid_t, length: Int) -> NSRect? {
        guard AXIsProcessTrusted(), let field = EditWatcher.focusedField(pid: pid) else { return nil }
        var rect: CGRect?
        // Best: the bounds of the inserted range, just before the caret.
        var rangeValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, &rangeValue) == .success,
           let rv = rangeValue, CFGetTypeID(rv) == AXValueGetTypeID() {
            var caret = CFRange()
            if AXValueGetValue(rv as! AXValue, .cfRange, &caret) {
                var inserted = CFRange(location: max(0, caret.location - length), length: min(length, caret.location))
                if let axRange = AXValueCreate(.cfRange, &inserted) {
                    var boundsValue: CFTypeRef?
                    if AXUIElementCopyParameterizedAttributeValue(field, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                                  axRange, &boundsValue) == .success,
                       let bv = boundsValue, CFGetTypeID(bv) == AXValueGetTypeID() {
                        var r = CGRect.zero
                        if AXValueGetValue(bv as! AXValue, .cgRect, &r), r.width > 2, r.height > 2 { rect = r }
                    }
                }
            }
        }
        // Fallback: the text box itself, if it's a sensible size (not a whole document). Terminals
        // report their whole pane and no caret position, but typing happens at the bottom of the pane:
        // aim at a band there.
        if rect == nil {
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            var posValue: CFTypeRef?, sizeValue: CFTypeRef?
            var pos = CGPoint.zero, size = CGSize.zero
            if AXUIElementCopyAttributeValue(field, kAXPositionAttribute as CFString, &posValue) == .success,
               AXUIElementCopyAttributeValue(field, kAXSizeAttribute as CFString, &sizeValue) == .success,
               let p = posValue, let s = sizeValue,
               AXValueGetValue(p as! AXValue, .cgPoint, &pos), AXValueGetValue(s as! AXValue, .cgSize, &size),
               size.width > 10, size.height > 8 {
                if size.height < 220 {
                    rect = CGRect(origin: pos, size: size)
                } else if terminals.contains(bundleID) {
                    rect = CGRect(x: pos.x + 12, y: pos.y + size.height - 130, width: size.width - 24, height: 110)
                }
            }
        }
        guard var r = rect else { return nil }
        // Keep the effect to a readable area: very long pastes get the last ~3 lines' worth.
        if r.height > 160 { r = CGRect(x: r.minX, y: r.maxY - 160, width: r.width, height: 160) }
        if r.width > 1400 { r.size.width = 1400 }
        // Accessibility uses a top-left origin on the primary screen; Cocoa uses bottom-left.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    // MARK: animation

    private static func animate(onto target: NSRect) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(target) }) ?? NSScreen.main else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.setFrame(screen.frame, display: false)
        guard let root = panel.contentView?.layer else { return }
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        panel.orderFrontRegardless()

        // Target in the window's coordinates (layer origin bottom-left, like Cocoa).
        let t = target.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY).insetBy(dx: -6, dy: -4)
        let top = screen.frame.height
        let warm = NSColor(red: 1.0, green: 0.93, blue: 0.86, alpha: 1)
        let red = NSColor(red: 0.92, green: 0.30, blue: 0.24, alpha: 1)

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                root.sublayers?.forEach { $0.removeFromSuperlayer() }
                panel.orderOut(nil)
            }
        }

        // 1. The column of light: falls from the top of the screen onto the text, then fades.
        let column = CAGradientLayer()
        let columnWidth = max(t.width, 48)
        column.frame = CGRect(x: t.midX - columnWidth / 2, y: t.maxY, width: columnWidth, height: top - t.maxY)
        column.colors = [warm.withAlphaComponent(0.42).cgColor, warm.withAlphaComponent(0.10).cgColor,
                         warm.withAlphaComponent(0).cgColor]
        column.locations = [0, 0.35, 1]
        column.startPoint = CGPoint(x: 0.5, y: 0)   // bottom (at the text) is brightest
        column.endPoint = CGPoint(x: 0.5, y: 1)
        let feather = CAGradientLayer()             // soft left/right edges
        feather.frame = column.bounds
        feather.colors = [NSColor.clear.cgColor, NSColor.white.cgColor, NSColor.white.cgColor, NSColor.clear.cgColor]
        feather.locations = [0, 0.25, 0.75, 1]
        feather.startPoint = CGPoint(x: 0, y: 0.5)
        feather.endPoint = CGPoint(x: 1, y: 0.5)
        column.mask = feather
        root.addSublayer(column)
        column.anchorPoint = CGPoint(x: 0.5, y: 0)
        column.position = CGPoint(x: t.midX, y: t.maxY)
        let drop = CABasicAnimation(keyPath: "transform.scale.y")
        drop.fromValue = 0.0
        drop.toValue = 1.0
        drop.duration = 0.22
        drop.timingFunction = CAMediaTimingFunction(name: .easeIn)
        column.anchorPoint = CGPoint(x: 0.5, y: 1)   // grow downward from the top of the screen
        column.position = CGPoint(x: t.midX, y: top)
        column.add(drop, forKey: "drop")
        fade(column, from: 1, to: 0, delay: 0.24, duration: 0.5)

        // 2. The landing glow on the text.
        let glow = CALayer()
        glow.frame = t
        glow.cornerRadius = 6
        glow.backgroundColor = warm.withAlphaComponent(0.20).cgColor
        glow.borderColor = warm.withAlphaComponent(0.75).cgColor
        glow.borderWidth = 1
        glow.shadowColor = red.cgColor
        glow.shadowRadius = 14
        glow.shadowOpacity = 0.9
        glow.shadowOffset = .zero
        glow.opacity = 0
        root.addSublayer(glow)
        let pop = CAKeyframeAnimation(keyPath: "opacity")
        pop.values = [0, 1, 1, 0]
        pop.keyTimes = [0, 0.15, 0.45, 1]
        pop.beginTime = CACurrentMediaTime() + 0.2
        pop.duration = 0.7
        glow.add(pop, forKey: "pop")
        let settle = CABasicAnimation(keyPath: "transform.scale")
        settle.fromValue = 1.06
        settle.toValue = 1.0
        settle.beginTime = pop.beginTime
        settle.duration = 0.3
        settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
        glow.add(settle, forKey: "settle")

        // 3. A sheen sweeping left to right across the text.
        let sheenHost = CALayer()
        sheenHost.frame = t
        sheenHost.cornerRadius = 6
        sheenHost.masksToBounds = true
        let sheen = CAGradientLayer()
        sheen.frame = CGRect(x: -t.width * 0.4, y: 0, width: t.width * 0.4, height: t.height)
        sheen.colors = [NSColor.clear.cgColor, NSColor.white.withAlphaComponent(0.55).cgColor, NSColor.clear.cgColor]
        sheen.startPoint = CGPoint(x: 0, y: 0.5)
        sheen.endPoint = CGPoint(x: 1, y: 0.5)
        sheenHost.addSublayer(sheen)
        root.addSublayer(sheenHost)
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -t.width * 0.2
        sweep.toValue = t.width * 1.2
        sweep.beginTime = CACurrentMediaTime() + 0.26
        sweep.duration = 0.45
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sweep.fillMode = .both
        sheen.add(sweep, forKey: "sweep")

        // 4. A few sparks flying up off the text.
        let sparks = CAEmitterLayer()
        sparks.emitterPosition = CGPoint(x: t.midX, y: t.midY)
        sparks.emitterSize = CGSize(width: t.width, height: t.height * 0.6)
        sparks.emitterShape = .rectangle
        let cell = CAEmitterCell()
        cell.contents = sparkImage()
        cell.birthRate = 0
        cell.lifetime = 0.8
        cell.lifetimeRange = 0.3
        cell.velocity = 70
        cell.velocityRange = 40
        cell.emissionLongitude = .pi / 2       // upward
        cell.emissionRange = .pi / 3
        cell.yAcceleration = -60
        cell.scale = 0.5
        cell.scaleRange = 0.3
        cell.alphaSpeed = -1.3
        cell.color = warm.cgColor
        sparks.emitterCells = [cell]
        root.addSublayer(sparks)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            sparks.setValue(min(Float(t.width) * 0.6, 260), forKeyPath: "emitterCells.@0.birthRate")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                sparks.setValue(0, forKeyPath: "emitterCells.@0.birthRate")
            }
        }

        // Keeps the transaction (and the window) alive until everything has played.
        let keepAlive = CABasicAnimation(keyPath: "opacity")
        keepAlive.fromValue = 1
        keepAlive.toValue = 1
        keepAlive.duration = 1.15
        root.add(keepAlive, forKey: "keepAlive")
        CATransaction.commit()
    }

    private static func fade(_ layer: CALayer, from: Float, to: Float, delay: CFTimeInterval, duration: CFTimeInterval) {
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = from
        a.toValue = to
        a.beginTime = CACurrentMediaTime() + delay
        a.duration = duration
        a.fillMode = .forwards
        a.isRemovedOnCompletion = false
        layer.add(a, forKey: "fade")
    }

    private static func sparkImage() -> CGImage? {
        let size = 12
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let colors = [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)] as CFArray
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
            ctx.drawRadialGradient(g, startCenter: CGPoint(x: 6, y: 6), startRadius: 0,
                                   endCenter: CGPoint(x: 6, y: 6), endRadius: 6, options: [])
        }
        return ctx.makeImage()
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
