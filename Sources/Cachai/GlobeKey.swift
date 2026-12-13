import AppKit
import Carbon

/// The 🌐 (Fn) key on its own: hold to talk, or tap to start and tap again to stop, in the last
/// language used. Fn is a modifier, so it is watched through modifier-change events (needs
/// Accessibility, which Cachai already has). Fn combined with another key (Fn+arrow, Fn+F5…) is
/// left alone: a short wait before recording lets those through.
final class GlobeKey {
    var onHoldStart: () -> Void = {}   // Fn held: start recording (hold mode)
    var onRelease: () -> Void = {}     // Fn released after onHoldStart
    var onTap: () -> Void = {}         // Fn tapped alone
    var enabled = true

    private var monitors: [Any] = []
    private var downAt: Date?
    private var otherKeyPressed = false
    private var holding = false
    private var pending: DispatchWorkItem?
    /// How long Fn must be held alone before recording starts.
    private let holdDelay: TimeInterval = 0.18

    func install() {
        let flags: (NSEvent) -> Void = { [weak self] in self?.flagsChanged($0) }
        let keys: (NSEvent) -> Void = { [weak self] _ in self?.otherKey() }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: keys) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { flags($0); return $0 }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { keys($0); return $0 }) { monitors.append(m) }
    }

    private func flagsChanged(_ event: NSEvent) {
        guard enabled, Int(event.keyCode) == kVK_Function else { return }
        let fnDown = event.modifierFlags.contains(.function)
        if fnDown && downAt == nil {
            downAt = Date()
            otherKeyPressed = false
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.downAt != nil, !self.otherKeyPressed else { return }
                self.holding = true
                self.onHoldStart()
            }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay, execute: work)
        } else if !fnDown, downAt != nil {
            pending?.cancel()
            downAt = nil
            if holding {
                holding = false
                onRelease()
            } else if !otherKeyPressed {
                onTap()
            }
        }
    }

    private func otherKey() {
        guard downAt != nil else { return }
        otherKeyPressed = true
        if !holding { pending?.cancel() }
    }
}
