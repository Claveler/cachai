import AppKit
import SwiftUI

/// "Noticed your edit" / "Learned from your edit", with Undo. Same glass look as the dictation bar,
/// at the top of the screen; never takes focus; goes away by itself.
final class LearnToastModel: ObservableObject {
    @Published var learned = false
    @Published var fix: LearnedFix?
    @Published var more = 0
    var onUndo: () -> Void = {}
    var onLearnNow: () -> Void = {}
}

struct LearnToastView: View {
    @ObservedObject var model: LearnToastModel
    private let accent = Brand.red

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: model.learned ? "sparkles" : "eye")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Circle().fill(model.learned ? accent : Color.secondary.opacity(0.6)))
            VStack(alignment: .leading, spacing: 3) {
                Text(model.learned ? "Learned from your edit" : "Noticed your edit")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                if let fix = model.fix {
                    HStack(spacing: 8) {
                        Text(fix.wrong).strikethrough().foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        Image(systemName: "arrow.right").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                        Text(fix.right).fontWeight(.semibold)
                            .lineLimit(1).truncationMode(.middle).layoutPriority(1)
                        if model.more > 0 {
                            Text("and \(model.more) more").font(.system(size: 12)).foregroundStyle(.secondary)
                                .fixedSize()
                        }
                    }
                    .font(.system(size: 14))
                    Text(subtitle(fix)).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button("Undo", action: model.onUndo)
                .buttonStyle(PanelButton())
                .help("Forget this fix")
            if !model.learned {
                Button("Learn now", action: model.onLearnNow)
                    .buttonStyle(PanelButton(role: .primary))
                    .help("Apply this fix from now on, without waiting to see it again")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: model.learned ? 440 : 520)
        .modifier(FallbackBackground())
    }

    private func subtitle(_ fix: LearnedFix) -> String {
        guard model.learned else { return "Do it once more and Cachai will learn it." }
        return fix.replaceDirectly ? "Cachai will fix this every time from now on."
                                   : "Cachai will fix this when the sentence fits."
    }
}

enum LearnToast {
    private static var panel: NSPanel?
    private static var host: NSView?
    private static let model = LearnToastModel()
    private static var hideWork: DispatchWorkItem?
    /// On screen or not, with an id per showing: a fade-out or a timer from an earlier toast checks
    /// the id and leaves a newer toast alone.
    private enum Presence: Equatable { case hidden, shown(UUID), hiding(UUID) }
    private static var presence = Presence.hidden

    static func show(_ outcome: Learning.Outcome, correctionFinal: String) {
        let all = outcome.learned + outcome.noticed
        guard let first = all.first else { return }
        model.learned = !outcome.learned.isEmpty
        model.fix = first
        model.more = all.count - 1
        model.onUndo = {
            Learning.forget(all, correctionFinal: correctionFinal)
            SettingsWindow.model.learned = Learning.loadFixes()
            hide()
        }
        model.onLearnNow = {
            let promoted = Learning.promote(all)
            SettingsWindow.model.learned = Learning.loadFixes()
            // Show the confirmation ("Learned from your edit") for a moment, then go.
            if let first = promoted.first { model.fix = first }
            model.learned = true
            DispatchQueue.main.async { fit() }   // narrower without the Learn now button
            hideWork?.cancel()
            let work = DispatchWorkItem { hide() }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
        }
        let panel = self.panel ?? make()
        self.panel = panel
        hideWork?.cancel()
        let showing = UUID()
        presence = .shown(showing)
        // Measure on the next pass, once SwiftUI has laid out this toast's content (its width
        // depends on it), then drop in.
        DispatchQueue.main.async {
            guard presence == .shown(showing) else { return }
            let target = frame()
            panel.setFrame(target.offsetBy(dx: 0, dy: 16), display: false)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.35
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 1.3, 0.4, 1)
                panel.animator().setFrame(target, display: true)
                panel.animator().alphaValue = 1
            }
        }
        let work = DispatchWorkItem { hide() }
        hideWork = work
        // A little longer when there's a choice to make (Learn now).
        DispatchQueue.main.asyncAfter(deadline: .now() + (model.learned ? 5.5 : 8), execute: work)
    }

    /// Top centre of the screen the pointer is on, at the content's size.
    private static func frame() -> NSRect {
        host?.layoutSubtreeIfNeeded()
        let size = host?.fittingSize ?? NSSize(width: 440, height: 70)
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        return NSRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 12,
                      width: size.width, height: size.height)
    }

    /// Follows a change of content while shown.
    private static func fit() {
        guard let panel, case .shown = presence else { return }
        let target = frame()
        guard target.size != panel.frame.size else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            panel.animator().setFrame(target, display: true)
        }
    }

    static func hide() {
        hideWork?.cancel()
        guard let panel, case .shown(let showing) = presence else { return }
        presence = .hiding(showing)
        let f = panel.frame
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            panel.animator().setFrame(f.offsetBy(dx: 0, dy: 16), display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            // A newer toast may have taken the spot during the fade: leave it be.
            guard presence == .hiding(showing) else { return }
            presence = .hidden
            panel.orderOut(nil)
        })
    }

    private static func make() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 70),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: LearnToastView(model: model).environment(\.controlActiveState, .key))
        host.sizingOptions = [.intrinsicContentSize]
        self.host = host
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = 22
            glass.contentView = host
            panel.contentView = glass
        } else {
            panel.contentView = host
        }
        return panel
    }
}
