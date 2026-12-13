import AppKit
import ApplicationServices

/// Pastes text into the frontmost app with Cmd+V, then restores the clipboard.
enum Paster {
    static func paste(_ text: String, into app: NSRunningApplication?) {
        let pasteboard = NSPasteboard.general
        let saved = snapshot(pasteboard)

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        if let app, app != NSWorkspace.shared.frontmostApplication {
            app.activate()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            sendCommandV()
            // Give the target app time to read the clipboard before putting the old contents back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { restore(saved, to: pasteboard) }
        }
    }

    /// Copies the selection in the frontmost app (Cmd+C) and returns it, putting the clipboard back.
    /// Waits up to ~0.4 s for the app to answer. Nil when nothing is selected.
    static func copySelection() -> String? {
        let pasteboard = NSPasteboard.general
        let saved = snapshot(pasteboard)
        let before = pasteboard.changeCount
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 0x08, keyDown: true)   // C
        let up = CGEvent(keyboardEventSource: source, virtualKey: 0x08, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
        var copied: String?
        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            if pasteboard.changeCount != before { copied = pasteboard.string(forType: .string); break }
        }
        if pasteboard.changeCount != before { restore(saved, to: pasteboard) }
        guard let text = copied, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private static func sendCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 0x09
        let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    private static func snapshot(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pb.pasteboardItems ?? []).map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types { if let data = item.data(forType: type) { dict[type] = data } }
            return dict
        }
    }

    private static func restore(_ items: [[NSPasteboard.PasteboardType: Data]], to pb: NSPasteboard) {
        guard !items.isEmpty else { return }
        pb.clearContents()
        let restored = items.map { dict -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in dict { item.setData(data, forType: type) }
            return item
        }
        pb.writeObjects(restored)
    }
}
