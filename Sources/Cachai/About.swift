import AppKit
import CoreText
import SwiftUI

/// "About Cachai", in the style of Raycast's: icon, name, version, maker, copyright.
struct AboutView: View {
    @Environment(\.colorScheme) private var colorScheme
    private let info = Bundle.main.infoDictionary ?? [:]
    private var version: String { info["CFBundleShortVersionString"] as? String ?? "0.0" }
    private var build: String { info["CFBundleVersion"] as? String ?? "0" }

    var body: some View {
        VStack(spacing: 0) {
            // Lockup: icon beside the wordmark, version under the wordmark.
            HStack(alignment: .center, spacing: 2) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 84, height: 84)
                VStack(alignment: .leading, spacing: 4) {
                    Text("cachai")
                        .font(AboutWindow.wordmarkFont)
                        .accessibilityLabel("Cachai")
                    Text("Version \(version) (\(build))")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 2)
                }
                .padding(.trailing, 6)   // optical balance: the icon carries transparent margin
            }
            Divider()
                .frame(width: 220)
                .padding(.top, 22)
            if let logo = AboutWindow.clavelLogo {
                Image(nsImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 94)
                    // Chrome needs contrast: on a light window, lift it off the background.
                    .shadow(color: .black.opacity(colorScheme == .light ? 0.22 : 0), radius: 1.5, y: 1)
                    .shadow(color: .black.opacity(colorScheme == .light ? 0.12 : 0), radius: 4, y: 2)
                    .accessibilityLabel("Clavel")
                    .padding(.top, 18)
            }
            Text("© 2026 Clavel Industrial. All Rights Reserved.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        }
        .padding(.top, 38)
        .padding(.bottom, 24)
        .frame(width: 340)
    }
}

enum AboutWindow {
    private static var window: NSWindow?

    /// The wordmark typeface: Zen Dots (SIL Open Font License), bundled with the app.
    static let wordmarkFont: Font = {
        if let url = Bundle.main.url(forResource: "ZenDots-Regular", withExtension: "ttf") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            return .custom("Zen Dots", size: 34)
        }
        return .system(size: 20, weight: .bold)
    }()

    /// The Clavel wordmark (without INDUSTRIAL) in chrome, shipped as a PNG in the app bundle.
    static let clavelLogo: NSImage? = {
        guard let url = Bundle.main.url(forResource: "clavel-chrome", withExtension: "png"),
              let image = NSImage(contentsOf: url), image.size.width > 0 else { return nil }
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
