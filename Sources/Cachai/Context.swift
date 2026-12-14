import AppKit
import ApplicationServices
import ScreenCaptureKit

/// What the user is typing into, captured when they start talking.
struct TargetContext {
    let app: NSRunningApplication?
    var appName: String { app?.localizedName ?? "Unknown app" }
    var windowTitle: String?
    var fieldText: String?
    /// The whole box before the paste, for spotting the user's edits afterwards.
    var fieldTextFull: String?
    var selectedText: String?
    var screenshotJPEG: Data?
    /// What the user's voice is for in this dictation.
    enum Intent: Equatable {
        /// Plain dictation: what they say is the text.
        case dictate
        /// Dictating to an AI agent: tasks get "Done means:" criteria (see Cleanup.promptModeSection).
        case prompt
        /// What they say is an instruction for this selected text.
        case edit(selection: String)
    }
    var intent = Intent.dictate
    var editSelection: String? { if case .edit(let s) = intent { s } else { nil } }
    var promptMode: Bool { intent == .prompt }

    /// `app`: the app to type into; defaults to the frontmost one (the Dock path passes the previous app).
    /// The screen showing the app's front window (where the user is typing), if any.
    static func screen(of app: NSRunningApplication?) -> NSScreen? {
        guard let pid = app?.processIdentifier else { return nil }
        let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                     as? [[String: Any]]) ?? []
        guard let info = infos.first(where: {
                  ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
              }),
              let dict = info[kCGWindowBounds as String] as? NSDictionary,
              let b = CGRect(dictionaryRepresentation: dict) else { return nil }
        // Window bounds have a top-left origin; screens use Cocoa's bottom-left.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let center = NSPoint(x: b.midX, y: primaryHeight - b.midY)
        return NSScreen.screens.first { $0.frame.contains(center) }
    }

    static func captureBasics(config: Config, app explicitApp: NSRunningApplication? = nil) -> TargetContext {
        let app = explicitApp ?? NSWorkspace.shared.frontmostApplication
        var ctx = TargetContext(app: app)
        let isAgent: Bool
        switch config.promptMode {
        case .always: isAgent = true
        case .off: isAgent = false
        case .auto: isAgent = app?.bundleIdentifier.map { config.promptApps.contains($0) } ?? false
        }
        ctx.intent = isAgent ? .prompt : .dictate
        guard let pid = app?.processIdentifier, AXIsProcessTrusted() else { return ctx }
        EditWatcher.enableAccessibility(pid: pid)
        let axApp = AXUIElementCreateApplication(pid)
        if let window: AXUIElement = axValue(axApp, kAXFocusedWindowAttribute) {
            ctx.windowTitle = axValue(window, kAXTitleAttribute)
        }
        guard config.sendFieldText || config.learnFromEdits,
              let field: AXUIElement = axValue(axApp, kAXFocusedUIElementAttribute) else { return ctx }
        if let value: String = axValue(field, kAXValueAttribute) {
            ctx.fieldTextFull = value                       // kept locally, for learning from edits
            if config.sendFieldText { ctx.fieldText = String(value.suffix(1500)) }   // sent to cleanup
        }
        if config.sendFieldText, let sel: String = axValue(field, kAXSelectedTextAttribute), !sel.isEmpty {
            ctx.selectedText = String(sel.prefix(1500))
        }
        return ctx
    }

    private static func axValue<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? T
    }

    /// Screenshot of the target app's frontmost window, long edge capped at 1024 px, as JPEG.
    static func screenshot(of app: NSRunningApplication?) async -> Data? {
        guard let pid = app?.processIdentifier else { return nil }
        // CGWindowList is ordered front to back, so the first normal window of the app is the one in use.
        let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                     as? [[String: Any]]) ?? []
        guard let windowID = infos.first(where: {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
        })?[kCGWindowNumber as String] as? CGWindowID else { return nil }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else { return nil }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let cfg = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            var w = window.frame.width * scale, h = window.frame.height * scale
            let longEdge = max(w, h)
            if longEdge > 1024 { w *= 1024 / longEdge; h *= 1024 / longEdge }   // 1568 px took 2.6 s to clean up, 1024 px 0.7 s
            cfg.width = Int(w)
            cfg.height = Int(h)
            cfg.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            let rep = NSBitmapImageRep(cgImage: image)
            return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
        } catch {
            NSLog("Cachai: screenshot failed: \(error.localizedDescription)")
            return nil
        }
    }
}
