import AppKit
import CoreText
import SwiftUI

/// "About Cachai", in the style of Raycast's: icon, name, version, maker, copyright.
struct AboutView: View {
    private let info = Bundle.main.infoDictionary ?? [:]
    private var version: String { info["CFBundleShortVersionString"] as? String ?? "0.0" }
    private var build: String { info["CFBundleVersion"] as? String ?? "0" }

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 104, height: 104)
            Text("cachai")
                .font(AboutWindow.wordmarkFont)
                .padding(.top, 12)
                .accessibilityLabel("Cachai")
            Text("Version \(version) (\(build))")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.top, 6)
            if let logo = AboutWindow.clavelLogo {
                Image(nsImage: logo)
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 72)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Clavel")
                    .padding(.top, 28)
            }
            Text("© 2026 Clavel Industrial. All Rights Reserved.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        }
        .padding(.top, 34)
        .padding(.bottom, 26)
        .frame(width: 300)
    }
}

enum AboutWindow {
    private static var window: NSWindow?

    /// The wordmark typeface: Zen Dots (SIL Open Font License), bundled with the app.
    static let wordmarkFont: Font = {
        if let url = Bundle.main.url(forResource: "ZenDots-Regular", withExtension: "ttf") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            return .custom("Zen Dots", size: 24)
        }
        return .system(size: 20, weight: .bold)
    }()

    /// The Clavel wordmark (without INDUSTRIAL), shipped as an SVG in the app bundle.
    static let clavelLogo: NSImage? = {
        guard let url = Bundle.main.url(forResource: "clavel", withExtension: "svg"),
              let image = NSImage(contentsOf: url), image.size.width > 0 else { return nil }
        image.isTemplate = true
        return image
    }()

    static func show() {
        if window == nil {
            let w = NSWindow(contentRect: .zero,
                             styleMask: [.titled, .closable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: AboutView())
            w.setContentSize(w.contentView?.fittingSize ?? NSSize(width: 300, height: 300))
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}
