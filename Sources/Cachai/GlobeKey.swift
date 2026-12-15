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
    var onKeyDown: () -> Void = {}                 // went down alone: a chance to start the microphone early
    var onHoldStart: (_ shift: Bool) -> Void = { _ in }   // held alone long enough: start recording (hold mode)
    var onRelease: () -> Void = {}                 // released after onHoldStart
    var onTap: (_ shift: Bool) -> Void = { _ in }  // tapped alone
    var onCombo: () -> Void = {}                   // another key pressed while held, after recording started
    var onAbort: () -> Void = {}                   // released after a combo (⌥N): nothing to do but tidy up
    var onRightShiftTap: () -> Void = {}           // Right ⇧ pressed and released alone (switch language)
    /// Switching it off mid-press forgets the press, so the next one starts clean.
    var enabled = true { didSet { if !enabled { reset() } } }
    /// How long the key must be held alone before recording starts.
    var holdDelay: TimeInterval = 0.18

    /// One press of the key, from down to up. Shift held at the press means "edit the selection".
    private enum Press {
        case up
        /// Down alone; recording starts when `hold` fires, unless another key or the release comes first.
        case waiting(shift: Bool, hold: DispatchWorkItem)
        /// Held alone past the delay: recording in hold mode.
        case holding
        /// Another key went down with it (⌥N for ñ): the user is typing, not dictating.
        case combo
    }
    private var press = Press.up
    private var monitors: [Any] = []
    /// Right ⇧ is down and no other key went down with it (a capital letter makes it typing).
    private var rightShiftAlone = false

    func install() {
        let flags: (NSEvent) -> Void = { [weak self] in self?.flagsChanged($0) }
        let keys: (NSEvent) -> Void = { [weak self] _ in self?.otherKey() }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: keys) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { flags($0); return $0 }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { keys($0); return $0 }) { monitors.append(m) }
    }

    private func flagsChanged(_ event: NSEvent) {
        if Int(event.keyCode) == kVK_RightShift {
            let down = event.modifierFlags.rawValue & UInt(NX_DEVICERSHIFTKEYMASK) != 0
            if down {
                rightShiftAlone = true
            } else if rightShiftAlone {
                rightShiftAlone = false
                onRightShiftTap()
            }
            return
        }
        rightShiftAlone = false   // another modifier with it (⌥⇧, ⌘⇧): a shortcut, not a tap
        guard enabled, Int(event.keyCode) == keyCode else { return }
        let down: Bool
        switch keyCode {
        case kVK_Function: down = event.modifierFlags.contains(.function)
        case kVK_RightCommand: down = event.modifierFlags.rawValue & UInt(NX_DEVICERCMDKEYMASK) != 0
        default: down = event.modifierFlags.rawValue & UInt(NX_DEVICERALTKEYMASK) != 0
        }
        switch (press, down) {
        case (.up, true):
            let shift = event.modifierFlags.contains(.shift)
            let hold = DispatchWorkItem { [weak self] in self?.holdElapsed() }
            press = .waiting(shift: shift, hold: hold)
            onKeyDown()
            DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay, execute: hold)
        case (.waiting(let shift, let hold), false):
            hold.cancel()
            press = .up
            onTap(shift)
        case (.holding, false):
            press = .up
            onRelease()
        case (.combo, false):
            press = .up
            onAbort()
        default:
            break   // repeated down, or an up without a down (the press began while switched off)
        }
    }

    private func holdElapsed() {
        guard case .waiting(let shift, _) = press else { return }
        press = .holding
        onHoldStart(shift)
    }

    /// Keys Cachai itself sends (the Cmd+C that copies a selection) aren't the user's combos.
    private var ignoreKeysUntil = Date.distantPast
    func ignoreKeys(for seconds: TimeInterval) { ignoreKeysUntil = Date().addingTimeInterval(seconds) }

    private func otherKey() {
        guard Date() > ignoreKeysUntil else { return }
        rightShiftAlone = false
        switch press {
        case .waiting(_, let hold):
            hold.cancel()
            press = .combo
        case .holding:
            press = .combo        // ⌥N held a bit long: it was typing, not dictating
            onCombo()
        case .up, .combo:
            break
        }
    }

    private func reset() {
        if case .waiting(_, let hold) = press { hold.cancel() }
        press = .up
    }
}
