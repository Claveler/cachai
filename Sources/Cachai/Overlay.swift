import AppKit
import SwiftUI

/// The floating bar at the top of the screen: language picker, live words, level meter,
/// Cancel and Send. While listening it is the key window, which is what gives macOS's
/// Liquid Glass its full (active) look; it hands focus back before the paste.
final class OverlayModel: ObservableObject {
    enum Phase: Equatable {
        case listening, transcribing, cleaning, done, message
    }

    @Published var phase: Phase = .listening
    @Published var language: Language = .english
    @Published var text = ""
    @Published var note: String?
    @Published var levels: [Float] = Array(repeating: 0, count: 24)
    @Published var words: [Word] = []
    /// True for a moment after the paste: the words the cleanup changed glow in the accent.
    @Published var highlight = false
    @Published var checkProgress: CGFloat = 0
    /// Dictation, prompt or edit: shown as a badge next to the language.
    @Published var intent = TargetContext.Intent.dictate

    var onSend: () -> Void = {}
    var onCancel: () -> Void = {}
    var onLanguage: (Language) -> Void = { _ in }
}

struct OverlayView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            // The Cachai mark, quiet: same grey as secondary text, text-sized.
            Image(nsImage: Glyph.menuBar())
                .renderingMode(.template)
                .resizable()
                .frame(width: 18, height: 18)
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
                .accessibilityLabel("Cachai")
            languagePicker
            switch model.intent {
            case .edit:
                Text("Edit selection")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Brand.red))
                    .foregroundStyle(.white)
                    .help("What you say is an instruction for the selected text")
            case .prompt:
                Text("Prompt")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().strokeBorder(.secondary.opacity(0.6)))
                    .foregroundStyle(.secondary)
                    .help("Prompt mode: a task gets \"Done means:\" criteria for the agent")
            case .dictate:
                EmptyView()
            }
            VStack(alignment: .leading, spacing: 2) {
                if let status { Text(status).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary) }
                if model.words.isEmpty {
                    Text(placeholder)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    WordsView(words: model.words,
                              dimmed: model.phase == .transcribing || model.phase == .cleaning,
                              highlight: model.highlight)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let note = model.note {
                    Text(note).font(.system(size: 11)).foregroundStyle(.orange).lineLimit(2)
                }
            }
            trailing
        }
        .padding(.leading, 12)
        .padding(.trailing, 12)
        .padding(.vertical, 12)
        .frame(width: 600)
        .modifier(FallbackBackground())
    }

    private var status: String? {
        switch model.phase {
        case .listening: return nil
        case .transcribing: return "Transcribing…"
        case .cleaning: return "Cleaning up…"
        case .done: return "Pasted"
        case .message: return nil
        }
    }

    private var placeholder: String { model.phase == .listening ? "Start speaking…" : "" }

    // Language pill: a standard macOS pop-up menu (it places its own menu under the pill) in the
    // panels' glass pill style. Opens while listening; a plain label afterwards.
    private var languagePicker: some View {
        Menu {
            Picker("Language", selection: Binding(get: { model.language },
                                                  set: { model.onLanguage($0) })) {
                Text("English").tag(Language.english)
                    .keyboardShortcut("e", modifiers: [.control, .option])
                Text("Spanish").tag(Language.spanish)
                    .keyboardShortcut("s", modifiers: [.control, .option])
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 7) {
                Circle().fill(model.phase == .listening ? Brand.red : Color.secondary)
                    .frame(width: 8, height: 8)
                    .opacity(model.phase == .listening ? 0.55 + Double(model.levels.last ?? 0) * 0.45 : 1)
                Text(model.language.displayName).font(.system(size: 13, weight: .medium))
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(PanelButton())
        .fixedSize()
        .disabled(model.phase != .listening)
        .help("Language for this dictation. Tap Right ⇧ to switch")
    }

    @ViewBuilder private var trailing: some View {
        switch model.phase {
        case .listening:
            meter
            iconButton("xmark", help: "Cancel (Esc)", prominent: false, action: model.onCancel)
            iconButton("arrow.up", help: "Paste now (Enter)", prominent: true, action: model.onSend)
        case .transcribing, .cleaning:
            ProgressView().controlSize(.small)
            iconButton("xmark", help: "Cancel, don't paste", prominent: false, action: model.onCancel)
        case .done:
            DrawnCheck(progress: model.checkProgress)
        case .message:
            Image(systemName: "exclamationmark.circle.fill").font(.system(size: 18)).foregroundStyle(.orange)
        }
    }

    private func iconButton(_ symbol: String, help: String, prominent: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .bold))
        }
        .buttonStyle(PanelButton(role: prominent ? .primary : .secondary, icon: true))
        .help(help)
    }

    private var meter: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(Array(model.levels.enumerated()), id: \.offset) { _, level in
                Capsule()
                    .fill(Brand.red.opacity(0.8))
                    .frame(width: 3, height: 3 + CGFloat(level) * 20)
            }
        }
        .frame(height: 24)
        .animation(.linear(duration: 0.06), value: model.levels)
    }
}

/// Cachai's one red (the brand red), for every accent in the floating panels.
enum Brand {
    static let red = Color(nsRed)
    static let nsRed = NSColor(srgbRed: 0xD5 / 255, green: 0x2B / 255, blue: 0x1E / 255, alpha: 1)
}

/// The one button style of Cachai's floating panels (the bar and the toast): Liquid Glass.
/// - primary: glass under a brand red layer, white label (send, Learn now)
/// - secondary: clear glass (cancel, language, Undo)
/// Icon-only buttons are circles; buttons with text are pills.
struct PanelButton: ButtonStyle {
    enum Role { case primary, secondary }
    var role: Role = .secondary
    var icon = false

    func makeBody(configuration: Configuration) -> some View {
        let label = configuration.label
            .font(.system(size: 13, weight: role == .primary ? .semibold : .medium))
            .foregroundStyle(role == .primary ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
            .frame(width: icon ? 30 : nil, height: 30)
            .padding(.horizontal, icon ? 0 : 12)
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
        return Group {
            if #available(macOS 26, *) {
                // The red is drawn as a layer on the glass, not as a glass tint: macOS drops glass
                // tints in panels that aren't focused (the toast never is).
                let red = role == .primary ? Brand.red.opacity(0.88) : Color.clear
                if icon {
                    label.background(Circle().fill(red)).glassEffect(.regular.interactive(), in: Circle())
                } else {
                    label.background(Capsule().fill(red)).glassEffect(.regular.interactive(), in: Capsule())
                }
            } else {
                let fill = role == .primary ? AnyShapeStyle(Brand.red) : AnyShapeStyle(Color.primary.opacity(0.12))
                if icon { label.background(Circle().fill(fill)) } else { label.background(Capsule().fill(fill)) }
            }
        }
        .contentShape(icon ? AnyShape(Circle()) : AnyShape(Capsule()))
    }
}

/// Before macOS 26 there is no Liquid Glass: a tinted see-through bar instead.
struct FallbackBackground: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    static var tintOpacity = 0.68
    private let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content
        } else {
            content
                .background(shape.fill((scheme == .dark ? Color.black : Color.white).opacity(Self.tintOpacity)))
                .overlay(shape.strokeBorder(.white.opacity(0.3), lineWidth: 1))
        }
    }
}

final class Overlay {
    let model = OverlayModel()
    private var panel: NSPanel?
    private var host: NSView?
    /// The bar on screen. Each show gets a new id, and every delayed step (the deferred drop-in,
    /// becoming key, a scheduled hide, the end of a fade-out) checks it is still the same showing,
    /// so leftovers from the previous dictation can't touch the new bar.
    private enum Presence: Equatable {
        case hidden
        case shown(UUID)
        case hiding(UUID)
    }
    private var presence = Presence.hidden
    private var hideWork: DispatchWorkItem?
    private var lastLevelPush = Date.distantPast

    /// The screen the bar shows on: the one with the window being typed in (set per dictation).
    private var screen: NSScreen?

    func show(language: Language, intent: TargetContext.Intent = .dictate, on screen: NSScreen? = nil) {
        hideWork?.cancel()
        let showing = UUID()
        presence = .shown(showing)
        self.screen = screen
        model.intent = intent
        model.language = language
        model.phase = .listening
        model.text = ""
        model.words = []
        model.highlight = false
        model.checkProgress = 0
        model.note = nil
        model.levels = Array(repeating: 0, count: model.levels.count)
        let panel = self.panel ?? makePanel()
        self.panel = panel
        // Measure on the next pass: SwiftUI applies the cleared text only then, and measuring now
        // would open the bar at the height of the previous dictation.
        DispatchQueue.main.async { [self] in
            guard presence == .shown(showing) else { return }
            host?.layoutSubtreeIfNeeded()
            present(panel, showing)
        }
    }

    private func present(_ panel: NSPanel, _ showing: UUID) {
        // Drop in from under the menu bar with a little spring.
        let target = frame(for: panel)
        panel.setFrame(target.offsetBy(dx: 0, dy: 18).insetBy(dx: target.width * 0.03, dy: 0), display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.38
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 1.35, 0.4, 1)
            panel.animator().setFrame(target, display: true)
            panel.animator().alphaValue = 1
        }
        // Become the active window (full Liquid Glass look) only after half a second: a key combo
        // typed right away (Right ⌥ then N for ñ) must still reach the user's app.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.presence == .shown(showing), self.model.phase == .listening else { return }
            panel.makeKey()
        }
    }

    /// Gives keyboard focus back to the app the user was in, keeping the bar on screen.
    func releaseFocus() {
        guard let panel, panel.isKeyWindow else { return }
        panel.orderOut(nil)
        panel.orderFrontRegardless()
    }

    /// Safe to call from the audio thread; throttled to about 30 updates a second.
    func push(level: Float) {
        DispatchQueue.main.async { [self] in
            guard Date().timeIntervalSince(lastLevelPush) > 0.033 else { return }
            lastLevelPush = Date()
            model.levels.removeFirst()
            model.levels.append(level)
        }
    }

    func set(_ phase: OverlayModel.Phase, text: String? = nil, note: String? = nil) {
        hideWork?.cancel()
        model.phase = phase
        if let text {
            model.text = text
            switch phase {
            case .listening: model.words = Words.plain(text, prefix: "l")
            case .cleaning, .transcribing: model.words = Words.plain(text, prefix: "r")
            default: model.words = Words.plain(text, prefix: "m")
            }
        }
        if let note { model.note = note }
        resize()
    }

    /// After the paste: what Whisper heard turns into what was pasted. Changed words blur in and
    /// glow in the accent for a moment; the checkmark draws itself in.
    func done(raw: String, final: String, note: String?) {
        hideWork?.cancel()
        model.phase = .done
        model.note = note
        model.text = final
        model.words = Words.diff(raw: raw, final: final)
        model.highlight = true
        model.checkProgress = 0
        withAnimation(.easeOut(duration: 0.35).delay(0.1)) { model.checkProgress = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in self?.model.highlight = false }
        resize()
    }

    private func resize() {
        guard let panel, case .shown = presence else { return }
        // Let SwiftUI lay out first, then grow or shrink smoothly from the top edge.
        DispatchQueue.main.async { [self] in
            let target = frame(for: panel)
            guard target.size != panel.frame.size else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(target, display: true)
            }
        }
    }

    /// Where the red dot in the language pill is on screen (Cocoa coordinates), while the bar shows.
    /// The paste animation's dot sets off from here.
    var dotScreenPoint: NSPoint? {
        guard let panel, case .shown = presence, panel.alphaValue > 0.1 else { return nil }
        // Leading padding 12 + mark (4 + 18) + spacing 12 + pill padding ~10 + half the dot.
        return NSPoint(x: panel.frame.minX + 60, y: panel.frame.midY)
    }

    func hide(after seconds: TimeInterval = 0) {
        hideWork?.cancel()
        guard case .shown(let showing) = presence else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, let panel = self.panel, self.presence == .shown(showing) else { return }
            self.presence = .hiding(showing)
            let f = panel.frame
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.5, 0, 0.9, 0.6)
                panel.animator().setFrame(f.offsetBy(dx: 0, dy: 22).insetBy(dx: f.width * 0.06, dy: f.height * 0.1), display: true)
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                // A new dictation may have shown the bar again during the fade: leave it be.
                guard let self, self.presence == .hiding(showing) else { return }
                self.presence = .hidden
                panel.orderOut(nil)
            })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func makePanel() -> NSPanel {
        let panel = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 64),
                                 styleMask: [.nonactivatingPanel, .borderless],
                                 backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: OverlayView(model: model).environment(\.controlActiveState, .key))
        host.sizingOptions = [.intrinsicContentSize]
        self.host = host
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = 26
            glass.contentView = host
            panel.contentView = glass
        } else {
            panel.contentView = host
        }
        return panel
    }

    /// Top centre of the screen with the window being typed in (else the mouse's), just under the
    /// menu bar: rarely where you type.
    private func frame(for panel: NSPanel) -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = self.screen ?? NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = host?.fittingSize ?? NSSize(width: 600, height: 64)
        return NSRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 12,
                      width: size.width, height: size.height)
    }
}

/// Borderless panels refuse key status by default; the bar needs it for the active glass look and clicks.
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// An NSMenuItem that runs a closure, for small menus built on the fly.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() { handler() }
}
