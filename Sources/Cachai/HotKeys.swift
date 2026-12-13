import Carbon
import Foundation

/// Global shortcuts through Carbon's RegisterEventHotKey. It reports both press and release
/// (needed for hold-to-talk) and needs no Accessibility permission.
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    struct Handler {
        let pressed: () -> Void
        let released: () -> Void
    }

    private var handlers: [UInt32: Handler] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var installed = false

    static let ctrlOpt = UInt32(controlKey | optionKey)

    @discardableResult
    func register(id: UInt32, keyCode: Int, modifiers: UInt32,
                  pressed: @escaping () -> Void, released: @escaping () -> Void = {}) -> Bool {
        installIfNeeded()
        unregister(id: id)
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4449_4354), id: id) // "DICT"
        let status = RegisterEventHotKey(UInt32(keyCode), modifiers, hotKeyID,
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            NSLog("Cachai: could not register hotkey \(id), status \(status)")
            return false
        }
        refs[id] = ref
        handlers[id] = Handler(pressed: pressed, released: released)
        return true
    }

    func unregister(id: UInt32) {
        if let ref = refs.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
        handlers[id] = nil
    }

    fileprivate func fire(id: UInt32, pressed: Bool) {
        guard let handler = handlers[id] else { return }
        pressed ? handler.pressed() : handler.released()
    }

    private func installIfNeeded() {
        guard !installed else { return }
        installed = true
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return noErr }
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            let isPress = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let id = hotKeyID.id
            DispatchQueue.main.async { HotKeyCenter.shared.fire(id: id, pressed: isPress) }
            return noErr
        }, specs.count, &specs, nil, nil)
    }
}
