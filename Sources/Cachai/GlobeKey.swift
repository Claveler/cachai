import AppKit
import Carbon

/// A modifier key on its own (Right ⌥ by default, or 🌐 / Right ⌘): hold to talk, or tap to start
/// and tap again to stop, in the last language used. Modifiers are watched through modifier-change
/// events (needs Accessibility, which Cachai already has). The key combined with another key
/// (⌥N for ñ, 🌐+arrow…) is left alone: a short wait before recording lets quick combos through,
/// and a combo after recording started cancels it silently (onCombo).
final class GlobeKey {
    /// Which key triggers: kVK_RightOption, kVK_Function or kVK_RightCommand.
    var keyCode = kVK_RightOption
    var onCombo: () -> Void = {}      // another key pressed while held after recording started
    var onKeyDown: () -> Void = {}    // the key went down alone: a chance to start the microphone early
    var onAbort: () -> Void = {}      // it turned out to be a combo (⌥N) before anything started
    var onHoldStart: () -> Void = {}   // Fn held: start recording (hold mode)
    var onRelease: () -> Void = {}     // Fn released after onHoldStart
    var onTap: () -> Void = {}         // Fn tapped alone
    var enabled = true

    private var monitors: [Any] = []
    private var downAt: Date?
    /// Shift was held when the key went down: edit the selection instead of dictating.
    private(set) var withShift = false
    private var otherKeyPressed = false
    private var holding = false
    private var pending: DispatchWorkItem?
    /// How long Fn must be held alone before recording starts.
    var holdDelay: TimeInterval = 0.18

    func install() {
        let flags: (NSEvent) -> Void = { [weak self] in self?.flagsChanged($0) }
        let keys: (NSEvent) -> Void = { [weak self] _ in self?.otherKey() }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: keys) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { flags($0); return $0 }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { keys($0); return $0 }) { monitors.append(m) }
    }

    private func flagsChanged(_ event: NSEvent) {
        guard enabled, Int(event.keyCode) == keyCode else { return }
        let fnDown: Bool
        switch keyCode {
        case kVK_Function: fnDown = event.modifierFlags.contains(.function)
        case kVK_RightCommand: fnDown = event.modifierFlags.rawValue & UInt(NX_DEVICERCMDKEYMASK) != 0
        default: fnDown = event.modifierFlags.rawValue & UInt(NX_DEVICERALTKEYMASK) != 0
        }
        if fnDown && downAt == nil {
            downAt = Date()
            withShift = event.modifierFlags.contains(.shift)
            otherKeyPressed = false
            onKeyDown()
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
            } else {
                onAbort()
            }
        }
    }

    /// Keys Cachai itself sends (the Cmd+C that copies a selection) aren't the user's combos.
    private var ignoreKeysUntil = Date.distantPast
    func ignoreKeys(for seconds: TimeInterval) { ignoreKeysUntil = Date().addingTimeInterval(seconds) }

    private func otherKey() {
        guard downAt != nil, Date() > ignoreKeysUntil else { return }
        otherKeyPressed = true
        if holding {
            holding = false        // ⌥N held a bit long: it was typing, not dictating
            onCombo()
        } else {
            pending?.cancel()
        }
    }
}
