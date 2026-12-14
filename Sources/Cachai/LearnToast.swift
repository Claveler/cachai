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
    private let accent = Color(red: 0.92, green: 0.30, blue: 0.24)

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
                        Image(systemName: "arrow.right").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                        Text(fix.right).fontWeight(.semibold)
                        if model.more > 0 {
                            Text("and \(model.more) more").font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }
                    .font(.system(size: 14))
                    Text(subtitle(fix)).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button(action: model.onUndo) {
                Text("Undo")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Capsule().fill(Color.primary.opacity(0.12)))
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .help("Forget this fix")
            if !model.learned {
                Button(action: model.onLearnNow) {
                    Text("Learn now")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(accent))
                }
                .buttonStyle(.plain)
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
            hideWork?.cancel()
            let work = DispatchWorkItem { hide() }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
        }
        let panel = self.panel ?? make()
        self.panel = panel
        let size = host?.fittingSize ?? NSSize(width: 440, height: 70)
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        let target = NSRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 12,
                            width: size.width, height: size.height)
        hideWork?.cancel()
        panel.setFrame(target.offsetBy(dx: 0, dy: 16), display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.35
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 1.3, 0.4, 1)
            panel.animator().setFrame(target, display: true)
            panel.animator().alphaValue = 1
        }
        let work = DispatchWorkItem { hide() }
        hideWork = work
        // A little longer when there's a choice to make (Learn now).
        DispatchQueue.main.asyncAfter(deadline: .now() + (model.learned ? 5.5 : 8), execute: work)
    }

    static func hide() {
        hideWork?.cancel()
        guard let panel, panel.isVisible else { return }
        let f = panel.frame
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            panel.animator().setFrame(f.offsetBy(dx: 0, dy: 16), display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: { panel.orderOut(nil) })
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
        let host = NSHostingView(rootView: LearnToastView(model: model))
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
