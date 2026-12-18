import AppKit
import ApplicationServices
import Carbon

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum Mode { case hold, toggle }
    /// What one dictation knows while the microphone is on.
    private struct Recording {
        var language: Language
        var mode: Mode
        /// The app, field and selection at the start: where the text goes.
        let context: TargetContext
        /// The screenshot for cleanup, taken in the background while the user talks.
        let screenshot: Task<Data?, Never>?
        /// Live words heard before a language switch, kept in front of the new language's words.
        var previewPrefix = ""
    }
    /// The dictation, start to paste. Everything that only makes sense in one state lives in it,
    /// and `stateChanged` keeps the icon, the Esc/Return keys and the menu bar click in step.
    private enum State {
        case idle
        case recording(Recording)
        /// Whisper and cleanup are running. A result is pasted only while this id is still current:
        /// Cancel goes back to idle, so a late result finds a different state and is dropped.
        case processing(id: UUID)

        var kind: Int { switch self { case .idle: 0; case .recording: 1; case .processing: 2 } }
    }

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var state: State = .idle {
        didSet { if state.kind != oldValue.kind { stateChanged(from: oldValue) } }
    }
    /// A learning toast that arrived mid-dictation: shown once the dictation is over.
    private var pendingToast: (Learning.Outcome, String)?
    private var config = Store.loadConfig()
    private let recorder = Recorder()
    private let preview = LivePreview()
    private let overlay = Overlay()
    private var lastResult: String?
    private var lastNote: String?
    /// The last app the user was in that isn't Cachai: where a Dock-started dictation pastes.
    private var lastExternalApp: NSRunningApplication?
    private var lastLanguage: Language = .english {
        didSet {
            guard lastLanguage != oldValue else { return }
            config.lastLanguage = lastLanguage
            Store.saveConfig(config)
        }
    }
    private let globe = GlobeKey()
    /// Voice level for the living logo: rises with each loud buffer, decays between them.
    private var iconLevel: CGFloat = 0
    private var iconTimer: Timer?
    private let dockImage = NSImageView()

    private let hotKeyEnglish: UInt32 = 1
    private let hotKeySpanish: UInt32 = 2
    private let hotKeyEscape: UInt32 = 9
    private let hotKeyReturn: UInt32 = 10
    private let hotKeyEnter: UInt32 = 11
    /// A press shorter than this is a tap: recording keeps going until the next press.
    private let tapThreshold: TimeInterval = 0.4

    func applicationDidFinishLaunching(_ notification: Notification) {
        if config.showInDock { NSApp.setActivationPolicy(.regular) }
        lastExternalApp = NSWorkspace.shared.frontmostApplication
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            self?.lastExternalApp = app
        }
        Store.ensureGlossary()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        setIcon(.idle)
        statusItem.menu = menu

        NSApp.mainMenu = makeMainMenu()
        registerShortcuts()
        lastLanguage = config.lastLanguage
        globe.enabled = config.useGlobeKey
        globe.keyCode = config.triggerKeyCode
        globe.holdDelay = Double(config.triggerDelayMs) / 1000
        // Start the microphone as soon as the key goes down: by the time a tap ends or a hold counts,
        // it is listening, and the sound since the press is kept (pre-roll).
        globe.onKeyDown = { [weak self] in
            guard let self, case .idle = self.state else { return }
            try? self.recorder.warmUp(config: self.config)
        }
        // While the bar is up, a tap of Right ⇧ alone flips between English and Spanish.
        globe.onRightShiftTap = { [weak self] in
            guard let self, case .recording(let r) = self.state else { return }
            self.switchLanguage(to: r.language == .english ? .spanish : .english)
        }
        globe.onAbort = { [weak self] in
            guard let self, case .idle = self.state, !self.config.keepMicReady else { return }
            self.recorder.release()
        }
        globe.onCombo = { [weak self] in
            guard let self, case .recording(let r) = self.state, r.mode == .hold else { return }
            self.cancel()   // silently: no toast, the user was typing (⌥N for ñ)
        }
        globe.onHoldStart = { [weak self] shift in
            guard let self else { return }
            switch self.state {
            case .idle: self.start(self.lastLanguage, mode: .hold, edit: shift)
            case .recording(let r) where r.mode == .toggle: self.finish()
            default: break
            }
        }
        globe.onRelease = { [weak self] in
            guard let self else { return }
            self.shortcutReleased(self.lastLanguage)
        }
        globe.onTap = { [weak self] shift in
            guard let self else { return }
            switch self.state {
            case .idle: self.start(self.lastLanguage, mode: .toggle, edit: shift)
            case .recording: self.finish()
            case .processing: NSSound.beep()
            }
        }
        globe.install()
        EditWatcher.shared.onOutcome = { outcome, final in
            if case .idle = self.state { LearnToast.show(outcome, correctionFinal: final) }
            else { self.pendingToast = (outcome, final) }
        }
        SettingsWindow.model.onChange = { [weak self] in self?.settingsChanged($0) }
        SettingsWindow.model.suspendShortcuts = { [weak self] suspended in
            if suspended {
                HotKeyCenter.shared.unregister(id: self?.hotKeyEnglish ?? 1)
                HotKeyCenter.shared.unregister(id: self?.hotKeySpanish ?? 2)
            } else {
                self?.registerShortcuts()
            }
        }

        overlay.model.onSend = { [weak self] in self?.finish() }
        overlay.model.onCancel = { [weak self] in self?.cancel() }
        overlay.model.onLanguage = { [weak self] in self?.switchLanguage(to: $0) }

        Recorder.requestPermission { [weak self] granted in
            guard let self, granted, self.config.keepMicReady else { return }
            try? self.recorder.warmUp(config: self.config)
        }
        LivePreview.requestPermission()
        // Live words' models for both languages (newer engine): downloaded once, in the background.
        LivePreview.prepare(.english)
        LivePreview.prepare(.spanish)
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if config.cleanupEnabled && config.sendScreenshot && !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
        }
        Cleanup.warmUp(config: config)
        WhisperServer.shared.start(config: config)
        ScreenText.warmUp()
        ModelDownloader.shared.onStatus = { _ in SettingsWindow.model.downloadLabel = ModelDownloader.shared.label }
        ModelDownloader.shared.ensure(config: config)
        // After sleep (closed lid, plane), pick a cut-off download back up.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { ModelDownloader.shared.ensure(config: self.config) }
            // The audio engine doesn't survive sleep reliably: rebuild it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard !self.recorder.isRecording else { return }
                self.recorder.shutdown()
                if self.config.keepMicReady { try? self.recorder.warmUp(config: self.config) }
            }
        }

        // First run, or a permission was lost (e.g. after a rename): show what's missing.
        let missing = !AVPermission.mic || !AXIsProcessTrusted() || !LivePreview.authorized
        if missing { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { SettingsWindow.show(tab: .permissions) } }
    }

    func applicationWillTerminate(_ notification: Notification) {
        WhisperServer.shared.stop()
    }

    private func registerShortcuts() {
        HotKeyCenter.shared.register(id: hotKeyEnglish, keyCode: config.englishShortcut.keyCode,
                                     modifiers: config.englishShortcut.modifiers,
                                     pressed: { [weak self] in self?.shortcutPressed(.english) },
                                     released: { [weak self] in self?.shortcutReleased(.english) })
        HotKeyCenter.shared.register(id: hotKeySpanish, keyCode: config.spanishShortcut.keyCode,
                                     modifiers: config.spanishShortcut.modifiers,
                                     pressed: { [weak self] in self?.shortcutPressed(.spanish) },
                                     released: { [weak self] in self?.shortcutReleased(.spanish) })
    }

    /// A change from the Settings window: apply it now.
    private func settingsChanged(_ new: Config) {
        let old = config
        config = new
        if old.englishShortcut != new.englishShortcut || old.spanishShortcut != new.spanishShortcut {
            registerShortcuts()
        }
        if (old.keepMicReady, old.reduceNoise, old.inputDeviceUID) != (new.keepMicReady, new.reduceNoise, new.inputDeviceUID),
           !recorder.isRecording {
            recorder.shutdown()
            if new.keepMicReady { try? recorder.warmUp(config: new) }
        }
        globe.enabled = new.useGlobeKey
        globe.keyCode = new.triggerKeyCode
        globe.holdDelay = Double(new.triggerDelayMs) / 1000
        if old.showInDock != new.showInDock {
            NSApp.setActivationPolicy(new.showInDock ? .regular : .accessory)
            if !new.showInDock { SettingsWindow.show(tab: .general) }   // keep the window in front
        }
        if old.ollamaModel != new.ollamaModel || old.cleanupProvider != new.cleanupProvider
            || old.cleanupEnabled != new.cleanupEnabled {
            Cleanup.warmUp(config: new)
            ModelDownloader.shared.ensure(config: new)
        }
    }

    // MARK: Shortcuts

    private func shortcutPressed(_ language: Language) {
        switch state {
        case .idle: start(language, mode: .hold)
        case .recording(let r) where r.mode == .toggle: finish()
        default: NSSound.beep()
        }
    }

    private func shortcutReleased(_ language: Language) {
        // Either shortcut's release ends a hold (the language may have been switched in the bar).
        guard case .recording(var r) = state, r.mode == .hold else { return }
        if let started = recorder.startedAt, Date().timeIntervalSince(started) < tapThreshold {
            r.mode = .toggle   // it was a tap: keep recording until the next press
            state = .recording(r)
        } else {
            finish()
        }
    }

    // MARK: Recording flow

    // MARK: Dock

    /// Clicking the Dock icon: start (in the last language), or stop and paste.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        switch state {
        case .idle: startFromDock(lastLanguage)
        case .recording: finish()
        case .processing: NSSound.beep()
        }
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        if case .recording = state {
            menu.addItem(ClosureMenuItem(title: "Stop and paste") { [weak self] in self?.finish() })
            menu.addItem(ClosureMenuItem(title: "Cancel") { [weak self] in self?.cancel() })
        } else {
            menu.addItem(ClosureMenuItem(title: "Dictate in English") { [weak self] in self?.startFromDock(.english) })
            menu.addItem(ClosureMenuItem(title: "Dictate in Spanish") { [weak self] in self?.startFromDock(.spanish) })
        }
        return menu
    }

    /// The Dock click made Cachai the active app: hand focus back to the app the user was in,
    /// record for it, and paste there.
    private func startFromDock(_ language: Language) {
        guard case .idle = state else { return }
        let target = lastExternalApp
        target?.activate()
        start(language, mode: .toggle, target: target)
    }

    private func start(_ language: Language, mode: Mode, target: NSRunningApplication? = nil, edit: Bool = false) {
        Timing.begin()
        config = Store.loadConfig()
        lastLanguage = language
        var ctx = TargetContext.captureBasics(config: config, app: target)
        Timing.mark("read target app")
        ctx.screenshotJPEG = nil
        if edit {
            // Edit mode: what you say is an instruction for the selected text.
            guard config.cleanupEnabled else {
                overlay.show(language: language)
                overlay.set(.message, text: "Editing needs cleanup on (Settings › Cleanup)")
                overlay.hide(after: 2.5)
                recorder.release()
                return
            }
            globe.ignoreKeys(for: 0.8)   // our own Cmd+C must not count as a ⌥ combo
            guard let selection = Paster.copySelection() else {
                overlay.show(language: language)
                overlay.set(.message, text: "Select some text first, then hold ⇧ and \(config.triggerKeyLabel)")
                overlay.hide(after: 2.5)
                recorder.release()
                return
            }
            ctx.intent = .edit(selection: selection)
        }
        FallbackBackground.tintOpacity = min(max(config.overlayTint, 0), 1)
        LearnToast.hide()   // a new dictation takes the spot
        overlay.show(language: language, intent: ctx.promptMode && !config.cleanupEnabled ? .dictate : ctx.intent,
                     on: TargetContext.screen(of: ctx.app))
        Timing.mark("show bar")
        startPreview(language)
        Timing.mark("start live words")
        let preview = self.preview, overlay = self.overlay
        recorder.onBuffer = { preview.append($0) }
        recorder.onLevel = { [weak self] level in
            overlay.push(level: level)
            DispatchQueue.main.async { self.map { $0.iconLevel = max($0.iconLevel, CGFloat(level)) } }
        }
        do {
            try recorder.start(config: config)
        Timing.mark("start microphone")
        } catch {
            preview.stop()
            overlay.set(.message, text: "Microphone error: \(error.localizedDescription)")
            overlay.hide(after: 3)
            lastNote = "Microphone error: \(error.localizedDescription)"
            NSSound(named: "Basso")?.play()
            return
        }
        let app = ctx.app
        let screenshot = config.cleanupEnabled && config.sendScreenshot
            ? Task { await TargetContext.screenshot(of: app) } : nil
        state = .recording(Recording(language: language, mode: mode, context: ctx, screenshot: screenshot))
        prefillCleanup()
        if config.playSounds { NSSound(named: "Tink")?.play() }
        Timing.mark("ready")
    }

    /// Lets the cleanup model read the instructions and screenshot while the user talks (once the
    /// screenshot is in). The request at the end must start the same way, so it uses the same context.
    private func prefillCleanup() {
        guard case .recording(let r) = state else { return }
        let config = self.config, language = r.language, shot = r.screenshot
        var ctx = r.context
        Task.detached(priority: .utility) {
            ctx.screenshotJPEG = await shot?.value
            Cleanup.prefill(language: language, context: ctx, glossary: Glossary.load(), config: config)
        }
    }

    /// Side effects that belong to a state, applied on the way in and out of it.
    private func stateChanged(from old: State) {
        if case .recording = old { unregisterSessionKeys() }
        switch state {
        case .idle:
            setIcon(.idle)
            statusItem.button?.action = nil
            statusItem.menu = menu
            if let (outcome, final) = pendingToast {
                pendingToast = nil
                // After the bar and the paste effect have gone.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, case .idle = self.state else { return }
                    LearnToast.show(outcome, correctionFinal: final)
                }
            }
        case .recording:
            setIcon(.recording)
            registerSessionKeys()
        case .processing:
            setIcon(.processing)
        }
    }

    private func unregisterSessionKeys() {
        HotKeyCenter.shared.unregister(id: hotKeyEscape)
        HotKeyCenter.shared.unregister(id: hotKeyReturn)
        HotKeyCenter.shared.unregister(id: hotKeyEnter)
    }

    private func registerSessionKeys() {
        HotKeyCenter.shared.register(id: hotKeyEscape, keyCode: kVK_Escape, modifiers: 0,
                                     pressed: { [weak self] in self?.cancel() })
        // Return (or the keypad's Enter) pastes now, like the Send button.
        HotKeyCenter.shared.register(id: hotKeyReturn, keyCode: kVK_Return, modifiers: 0,
                                     pressed: { [weak self] in self?.finish() })
        HotKeyCenter.shared.register(id: hotKeyEnter, keyCode: kVK_ANSI_KeypadEnter, modifiers: 0,
                                     pressed: { [weak self] in self?.finish() })
        // While recording, a click on the icon stops and pastes instead of opening the menu.
        statusItem.menu = nil
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClickedWhileRecording)
    }

    private func startPreview(_ language: Language) {
        let problem = preview.start(language: language, hints: Glossary.load().previewHints(for: language))
        overlay.model.note = problem
        preview.onText = { [weak self] text in
            guard let self, case .recording(let r) = self.state else { return }
            let joined = r.previewPrefix.isEmpty ? text : r.previewPrefix + " " + text
            self.overlay.set(.listening, text: joined)
        }
    }

    /// From the bar's dropdown: the paste uses the new language; live words restart in it.
    private func switchLanguage(to language: Language) {
        guard case .recording(var r) = state, r.language != language else { return }
        r.language = language
        r.previewPrefix = overlay.model.text
        state = .recording(r)
        lastLanguage = language
        overlay.model.language = language
        preview.stop()
        startPreview(language)
        prefillCleanup()
    }

    @objc private func statusClickedWhileRecording() {
        if case .recording = state { finish() }
    }

    private func cancel() {
        if case .processing = state {
            // Too late to stop Whisper, but the result will be dropped instead of pasted.
            overlay.hide()
            backToIdle(note: "Cancelled")
            return
        }
        guard case .recording(let r) = state else { return }
        recorder.cancel()
        preview.stop()
        overlay.hide()
        r.screenshot?.cancel()
        backToIdle(note: "Cancelled")
    }

    private func finish() {
        guard case .recording(let r) = state else { return }
        let language = r.language, ctxAtStart = r.context
        let heardLive = overlay.model.text   // Apple's live words: a check on what Whisper adds
        preview.stop()
        guard let (wav, seconds) = recorder.stop() else { overlay.hide(); backToIdle(note: nil); return }
        if seconds < 0.3 {
            try? FileManager.default.removeItem(at: wav)
            overlay.hide()
            backToIdle(note: "Too short, ignored")
            return
        }
        overlay.set(.transcribing)
        let id = UUID()
        state = .processing(id: id)
        if config.playSounds { NSSound(named: "Pop")?.play() }

        let config = self.config
        let shotTask = r.screenshot
        let overlay = self.overlay
        let fake = ProcessInfo.processInfo.environment["CACHAI_FAKE_TRANSCRIPT"]   // for testing without a voice
        Task.detached(priority: .userInitiated) {
            var note: String?
            let glossary = Glossary.load()
            var raw = ""
            do {
                raw = try fake ?? Transcriber.transcribe(wav: wav, language: language,
                                                         hint: glossary.whisperHint(for: language), config: config)
            } catch {
                note = error.localizedDescription
            }
            try? FileManager.default.removeItem(at: wav)

            raw = Transcriber.dropInventedThanks(raw, live: heardLive)
            raw = Learning.applyDirectRules(glossary.applyHeardAs(raw))
            if config.formatCommands && ctxAtStart.editSelection == nil { raw = FormatCommands.apply(raw) }
            var final = raw
            let editing = ctxAtStart.editSelection != nil
            let snippet = editing ? nil : Snippets.match(raw)
            if let snippet {
                final = snippet   // a snippet trigger: paste the saved text as is
            } else if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && config.cleanupEnabled {
                let heardSoFar = raw
                await MainActor.run { if self.isProcessing(id) { overlay.set(.cleaning, text: heardSoFar) } }
                var ctx = ctxAtStart
                ctx.screenshotJPEG = await shotTask?.value
                do {
                    let cleaned = try await Cleanup.run(raw: raw, language: language, context: ctx,
                                                        glossary: glossary, config: config)
                    if editing || Cleanup.keepsWhatWasSaid(raw: raw, cleaned: cleaned) {
                        if !cleaned.isEmpty { final = cleaned }
                    } else {
                        note = "Cleanup changed what you said, pasted the transcript instead: \(cleaned.prefix(80))"
                    }
                } catch {
                    note = editing ? "Edit failed: \(error.localizedDescription). Your text is unchanged."
                                   : "Cleanup skipped: \(error.localizedDescription). Pasted the raw transcript."
                    if editing { final = "" }   // never paste the spoken instruction over the selection
                }
            }

            if snippet == nil { final = Style.enforce(final, config: config) }
            let text = final
            let heard = raw
            let finalNote = note
            await MainActor.run {
                guard self.isProcessing(id) else { return }   // cancelled while processing
                overlay.releaseFocus()   // keyboard back to the user's app before pasting
                if !text.isEmpty {
                    Paster.paste(text, into: ctxAtStart.app)
                    if let pid = ctxAtStart.app?.processIdentifier {
                        PasteEffect.play(pid: pid, text: text, from: overlay.dotScreenPoint)
                    }
                    if !editing && snippet == nil {
                        EditWatcher.shared.watch(app: ctxAtStart.app, before: ctxAtStart.fieldTextFull ?? "",
                                                 raw: heard, pasted: text)
                    }
                    self.lastResult = text
                    Store.appendHistory(app: ctxAtStart.appName, language: language, raw: heard,
                                        final: text, note: editing ? "edit of: \(ctxAtStart.editSelection!.prefix(80))" : (snippet != nil ? "snippet" : finalNote))
                }
                if finalNote != nil { NSSound(named: "Basso")?.play() }
                if text.isEmpty {
                    overlay.set(.message, text: finalNote ?? "Heard nothing")
                    overlay.hide(after: 2.5)
                } else {
                    overlay.done(raw: heard, final: text, note: finalNote)
                    overlay.hide(after: finalNote == nil ? 2.2 : 4)
                }
                self.backToIdle(note: text.isEmpty && finalNote == nil ? "Heard nothing" : finalNote)
            }
        }
    }

    private func isProcessing(_ id: UUID) -> Bool {
        if case .processing(let current) = state { return current == id }
        return false
    }

    private func backToIdle(note: String?) {
        lastNote = note
        state = .idle
    }

    // MARK: Icon

    private enum Icon { case idle, recording, processing }

    private func setIcon(_ icon: Icon) {
        iconTimer?.invalidate()
        iconTimer = nil
        if icon == .idle {
            statusItem.button?.image = Glyph.menuBar()
            statusItem.button?.image?.accessibilityDescription = "Cachai"
            NSApp.dockTile.contentView = nil
            NSApp.dockTile.display()
            return
        }
        // The logo comes alive: bars follow the voice while recording, ripple while processing.
        iconLevel = 0
        dockImage.imageScaling = .scaleProportionallyUpOrDown
        NSApp.dockTile.contentView = dockImage
        let started = Date()
        iconTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            self?.animateIcon(t: Date().timeIntervalSince(started))
        }
        animateIcon(t: 0)
    }

    private func animateIcon(t: TimeInterval) {
        let levels: [CGFloat]
        var barAlpha: CGFloat = 1
        if case .recording = state {
            let l = iconLevel
            iconLevel *= 0.82   // fast attack (from the audio), slow release
            let voice = [l * (0.7 + 0.3 * sin(t * 9)), l * (0.85 + 0.15 * sin(t * 7 + 1)), l * (0.7 + 0.3 * sin(t * 11 + 2))]
            // Breathing: in silence the bars slowly rise and fall (about 3 s a breath), so a pause
            // still reads as "listening"; the voice takes over as soon as it is louder.
            var rest: [CGFloat] = []
            for i in 0..<3 {
                let wave: Double = 0.5 + 0.5 * sin(t * 2.1 - Double(i) * 0.5)
                rest.append(CGFloat(0.12 + 0.18 * wave))
            }
            levels = (0..<3).map { max(voice[$0], rest[$0]) }
            // Breathing bars are faint; bars driven by the voice are solid. Blend between the two.
            let voicePeak = voice.max() ?? 0, restPeak = rest.max() ?? 1
            let drive = min(max((voicePeak - restPeak * 0.8) / (restPeak * 0.8), 0), 1)
            barAlpha = 0.45 + 0.55 * drive
            statusItem.button?.image = Glyph.menuBar(color: Brand.nsRed,
                                                     levels: levels, barAlpha: barAlpha)
        } else {
            levels = (0..<3).map { 0.35 + 0.35 * sin(t * 6 - Double($0) * 0.9) }   // a travelling ripple
            statusItem.button?.image = Glyph.menuBar(alpha: 0.75, levels: levels)
        }
        statusItem.button?.image?.accessibilityDescription = "Cachai"
        if config.showInDock {
            dockImage.image = Glyph.appIcon(levels: levels, barAlpha: barAlpha)
            NSApp.dockTile.display()
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        config = Store.loadConfig()
        menu.removeAllItems()

        menu.addItem(NSMenuItem(title: "About Cachai", action: #selector(showAbout), keyEquivalent: ""))
        menu.addItem(.separator())
        if config.useGlobeKey {
            menu.addItem(disabled: "\(config.triggerKeyLabel) dictates in \(lastLanguage.displayName) (the last language used)")
        }
        menu.addItem(NSMenuItem(title: "Dictate in English   \(config.englishShortcut.label)", action: #selector(menuDictateEnglish), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Dictate in Spanish   \(config.spanishShortcut.label)", action: #selector(menuDictateSpanish), keyEquivalent: ""))
        menu.addItem(.separator())

        if let last = lastResult {
            let short = last.count > 45 ? String(last.prefix(45)) + "…" : last
            menu.addItem(NSMenuItem(title: "Copy last: \(short)", action: #selector(copyLast), keyEquivalent: ""))
        }
        if let note = lastNote { menu.addItem(disabled: note) }
        if lastResult != nil || lastNote != nil { menu.addItem(.separator()) }

        let cleanup = NSMenuItem(title: "Clean up text", action: #selector(toggleClaude), keyEquivalent: "")
        cleanup.state = config.cleanupEnabled ? .on : .off
        menu.addItem(cleanup)
        let shot = NSMenuItem(title: "Include a screenshot for context", action: #selector(toggleScreenshot), keyEquivalent: "")
        shot.state = config.sendScreenshot ? .on : .off
        if !config.cleanupEnabled { shot.action = nil }
        menu.addItem(shot)
        let prompt = NSMenuItem(title: "Prompt mode (for AI agents)", action: #selector(togglePromptMode), keyEquivalent: "")
        prompt.state = config.promptMode != .off ? .on : .off
        if !config.cleanupEnabled { prompt.action = nil }
        menu.addItem(prompt)
        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Quit Cachai", action: #selector(quit), keyEquivalent: "q"))
        for item in menu.items where item.action != nil { item.target = self }
    }

    @objc private func openSettingsWindow() { SettingsWindow.show() }

    @objc private func togglePromptMode() {
        config.promptMode = config.promptMode == .off ? .auto : .off
        Store.saveConfig(config)
        SettingsWindow.model.config.promptMode = config.promptMode
    }

    /// The app's own menu bar (shown while Settings or About is in front): ⌘, and the Edit
    /// commands, without which ⌘V would not paste a key into the Settings fields.
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Cachai", action: #selector(showAbout), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Cachai", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Cachai", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = window
        main.addItem(windowItem)
        return main
    }

    private func mark(_ ok: Bool) -> String { ok ? "✓  " : "✗  " }

    // Started from the menu: tap mode, stop by clicking the icon (or a shortcut), Esc cancels.
    @objc private func menuDictateEnglish() { start(.english, mode: .toggle) }
    @objc private func menuDictateSpanish() { start(.spanish, mode: .toggle) }

    @objc private func copyLast() {
        guard let last = lastResult else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(last, forType: .string)
    }

    @objc private func toggleClaude() {
        config.cleanupEnabled.toggle()
        Store.saveConfig(config)
        Cleanup.warmUp(config: config)
    }

    @objc private func toggleScreenshot() {
        config.sendScreenshot.toggle()
        Store.saveConfig(config)
        if config.sendScreenshot && !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
    }

    @objc private func openGlossary() { openInTextEdit(Store.glossaryURL) }
    @objc private func openSettings() { Store.saveConfig(config); openInTextEdit(Store.configURL) }
    @objc private func openHistory() {
        if !FileManager.default.fileExists(atPath: Store.logURL.path) {
            try? "".write(to: Store.logURL, atomically: true, encoding: .utf8)
        }
        openInTextEdit(Store.logURL)
    }

    @objc private func openPrivacy() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security")!)
    }

    @objc private func showAbout() { AboutWindow.show() }

    @objc private func quit() { NSApp.terminate(nil) }

    private func openInTextEdit(_ url: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-e", url.path]
        try? p.run()
    }
}

import AVFoundation
enum AVPermission {
    static var mic: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
}

extension NSMenu {
    func addItem(disabled title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        addItem(item)
    }
}

// Test: CACHAI_FX_TEST="text" CACHAI_FIND_APP="cmux" plays the paste animation on that text if it is
// visible in the app's window (nothing is pasted), logs each step to stderr, and exits after 3 s.
if let needle = ProcessInfo.processInfo.environment["CACHAI_FX_TEST"],
   let appName = ProcessInfo.processInfo.environment["CACHAI_FIND_APP"],
   let target = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == appName }) {
    PasteEffect.debug = true
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    PasteEffect.play(pid: target.processIdentifier, text: needle)
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
    NSApp.run()
}

// Test: CACHAI_REC_TEST=seconds records that long with the real microphone and prints the WAV's length.
if let t = ProcessInfo.processInfo.environment["CACHAI_REC_TEST"], let seconds = Double(t) {
    let recorder = Recorder()
    var config = Store.loadConfig()
    config.keepMicReady = false
    do {
        try recorder.warmUp(config: config)
        Thread.sleep(forTimeInterval: 0.5)   // pre-roll fills
        try recorder.start(config: config)
        print("recording: \(recorder.isRecording)")
        Thread.sleep(forTimeInterval: seconds)
        if let (url, took) = recorder.stop() {
            let file = try AVAudioFile(forReading: url)
            print(String(format: "took %.2f s, wav %.2f s (pre-roll included), recording after stop: %@",
                         took, Double(file.length) / file.fileFormat.sampleRate, recorder.isRecording ? "yes" : "no"))
            try? FileManager.default.removeItem(at: url)
        } else { print("stop returned nothing") }
        print("second stop: \(recorder.stop() == nil ? "nothing, as expected" : "UNEXPECTED")")
    } catch { print("error: \(error.localizedDescription)") }
    exit(0)
}

// Test: CACHAI_WATCH_TEST="pasted text" CACHAI_FIND_APP="cmux" runs the edit watcher on that app for
// up to 20 s as if the text had just been pasted, printing the toast's fixes (saved like a real edit).
if let pasted = ProcessInfo.processInfo.environment["CACHAI_WATCH_TEST"],
   let appName = ProcessInfo.processInfo.environment["CACHAI_FIND_APP"],
   let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == appName }) {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    EditWatcher.shared.onOutcome = { outcome, final in
        print("toast: " + (outcome.noticed + outcome.learned).map { "\($0.wrong) → \($0.right)" }.joined(separator: "; ")
              + " (final: \(final))")
        exit(0)
    }
    EditWatcher.shared.watch(app: app, before: "", raw: pasted, pasted: pasted)
    if let t = ProcessInfo.processInfo.environment["CACHAI_WATCH_SEND"], let after = Double(t) {
        DispatchQueue.main.asyncAfter(deadline: .now() + after) { EditWatcher.shared.simulateSend() }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { print("no toast in 20 s"); exit(0) }
    NSApplication.shared.run()
}

// Test: CACHAI_MODEL_TEST=1 checks the local cleanup model (pulling it if missing) and prints each status for 5 s.
if ProcessInfo.processInfo.environment["CACHAI_MODEL_TEST"] == "1" {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    ModelDownloader.shared.onStatus = { _ in print("status: \(ModelDownloader.shared.label.isEmpty ? "(checking)" : ModelDownloader.shared.label)") }
    var config = Store.loadConfig()
    if let url = ProcessInfo.processInfo.environment["CACHAI_MODEL_URL"] { config.ollamaURL = url }
    ModelDownloader.shared.ensure(config: config)
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { exit(0) }
    NSApplication.shared.run()
}

// Test: CACHAI_LEARN_TEST="pasted|final" prints the fixes that edit would teach (nothing saved), and exits.
if let t = ProcessInfo.processInfo.environment["CACHAI_LEARN_TEST"] {
    let parts = t.components(separatedBy: "|")
    if let found = Learning.fixes(pasted: parts[0], final: parts.count > 1 ? parts[1] : "") {
        for (w, r) in found { print("\(w) → \(r)") }
    } else { print("(nothing to learn)") }
    exit(0)
}

// Test: CACHAI_STYLE_TEST="text" prints the text after the enforced style rules, and exits.
if let t = ProcessInfo.processInfo.environment["CACHAI_STYLE_TEST"] {
    print(Style.enforce(t, config: Store.loadConfig()))
    exit(0)
}

// Test: CACHAI_TOAST_TEST=1 shows a "Noticed your edit" toast (nothing is saved unless a button is pressed).
if ProcessInfo.processInfo.environment["CACHAI_TOAST_TEST"] == "1" {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    DispatchQueue.main.async {
        LearnToast.show(Learning.Outcome(noticed: [LearnedFix(wrong: "clock", right: "Claude", count: 1, lastSeen: Date())]),
                        correctionFinal: "")
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 6) { exit(0) }
    NSApp.run()
}

// Test: CACHAI_MENU_TEST=1 shows the bar for a few seconds, without the microphone.
if ProcessInfo.processInfo.environment["CACHAI_MENU_TEST"] == "1" {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    let overlay = Overlay()
    DispatchQueue.main.async { overlay.show(language: .english) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { exit(0) }
    NSApp.run()
}

// Test: CACHAI_LIVE_TEST=<audio file> CACHAI_LIVE_LANG=es feeds a recording through the live words
// and prints what they showed.
if let path = ProcessInfo.processInfo.environment["CACHAI_LIVE_TEST"] {
    let lang: Language = ProcessInfo.processInfo.environment["CACHAI_LIVE_LANG"] == "es" ? .spanish : .english
    let preview = LivePreview()
    var last = ""
    preview.onText = { last = $0 }
    print("note:", preview.start(language: lang, hints: []) ?? "none")
    let file = try! AVAudioFile(forReading: URL(fileURLWithPath: path))
    DispatchQueue.global().async {
        while true {
            guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4800),
                  (try? file.read(into: buf)) != nil, buf.frameLength > 0 else { break }
            preview.append(buf)
            Thread.sleep(forTimeInterval: 0.1)
        }
        Thread.sleep(forTimeInterval: 2)
        DispatchQueue.main.async { print("live words:", last); preview.stop(); exit(0) }
    }
    RunLoop.main.run()
}

// Test: CACHAI_FORMAT_TEST="text" prints the text after spoken formatting commands, and exits.
if let t = ProcessInfo.processInfo.environment["CACHAI_FORMAT_TEST"] {
    print(FormatCommands.apply(t).replacingOccurrences(of: "\n", with: "⏎"))
    exit(0)
}

// Test: CACHAI_PASTE_TEST="text" puts the text on the clipboard as a paste would (no Cmd+V), then
// reads it from another process 2 s later, like a slow app, and prints what it got and what the
// clipboard holds afterwards. CACHAI_PASTE_NOREAD=1 skips the read, to see the timeout restore.
if let text = ProcessInfo.processInfo.environment["CACHAI_PASTE_TEST"] {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    Paster.readTimeout = 4
    let t0 = Date()
    let markSent = Paster.stage(text) { read in
        print(String(format: "restored after %.1f s (%@): clipboard now \"%@\"", Date().timeIntervalSince(t0),
                     read ? "read" : "timeout", NSPasteboard.general.string(forType: .string) ?? "nil"))
        exit(0)
    }
    markSent()
    if ProcessInfo.processInfo.environment["CACHAI_PASTE_NOREAD"] != "1" {
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pbpaste")
            p.standardOutput = out
            try? p.run(); p.waitUntilExit()
            print("slow app read after 2 s: \"\(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))\"")
        }
    }
    NSApp.run()
}

// Test: CACHAI_GUARD_TEST="heard|cleaned" prints whether the cleanup would be kept;
// CACHAI_THANKS_TEST="heard|live words" prints the transcript after the invented-thanks check.
if let t = ProcessInfo.processInfo.environment["CACHAI_GUARD_TEST"], let bar = t.firstIndex(of: "|") {
    print(Cleanup.keepsWhatWasSaid(raw: String(t[..<bar]), cleaned: String(t[t.index(after: bar)...])) ? "keep" : "REJECT")
    exit(0)
}
if let t = ProcessInfo.processInfo.environment["CACHAI_THANKS_TEST"], let bar = t.firstIndex(of: "|") {
    print(Transcriber.dropInventedThanks(String(t[..<bar]), live: String(t[t.index(after: bar)...])))
    exit(0)
}

// Test: CACHAI_HTML_TEST="markdown" prints whether it counts as formatted and the HTML it pastes.
if let md = ProcessInfo.processInfo.environment["CACHAI_HTML_TEST"] {
    print(RichText.hasFormatting(md) ? "formatted" : "plain")
    print(RichText.html(md))
    exit(0)
}

// Test: CACHAI_FIND_TEST="text" CACHAI_FIND_APP="cmux" screenshots that app's window, finds the text,
// prints where and how long it took (read-only), and exits.
if let needle = ProcessInfo.processInfo.environment["CACHAI_FIND_TEST"],
   let appName = ProcessInfo.processInfo.environment["CACHAI_FIND_APP"],
   let target = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == appName }) {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        for accurate in [false, true] {
            let t0 = Date()
            let lines = await ScreenText.windowLines(pid: target.processIdentifier, accurate: accurate)
            let match = ScreenText.find(needle, in: lines)
            if ProcessInfo.processInfo.environment["CACHAI_FIND_DUMP"] == "1",
               let snap = await ScreenText.windowSnapshot(pid: target.processIdentifier, accurate: accurate) {
                print("   window \(snap.bounds), image \(snap.image.width)x\(snap.image.height)")
            }
            if ProcessInfo.processInfo.environment["CACHAI_FIND_DUMP"] == "1" {
                for l in lines.suffix(25) { print("   [\(Int(l.rect.minY))] \(l.text)") }
            }
            print(String(format: "%@ %.2fs, %d lines read -> ", accurate ? "accurate" : "fast", Date().timeIntervalSince(t0), lines.count)
                  + (match.map { "found at \(Int($0.rect.minX)),\(Int($0.rect.minY)) \(Int($0.rect.width))x\(Int($0.rect.height)), coverage \(String(format: "%.2f", $0.coverage)): \"\($0.text)\"" } ?? "not found"))
        }
        done.signal()
    }
    done.wait()
    exit(0)
}

// Test: CACHAI_CLEANUP_TEST=/cases.tsv (app<TAB>lang<TAB>transcript per line, optional
// CACHAI_TEST_SHOT=/screenshot.jpg) runs the real cleanup on each line, prints timing and output, exits.
if let cases = ProcessInfo.processInfo.environment["CACHAI_CLEANUP_TEST"] {
    let config = Store.loadConfig()
    let glossary = Glossary.load()
    let shot = ProcessInfo.processInfo.environment["CACHAI_TEST_SHOT"].flatMap { FileManager.default.contents(atPath: $0) }
    let lines = ((try? String(contentsOfFile: cases, encoding: .utf8)) ?? "").split(separator: "\n")
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        for line in lines {
            let f = line.split(separator: "\t", maxSplits: 3).map(String.init)
            guard f.count >= 3 else { continue }
            var ctx = TargetContext(app: nil)
            if f.count == 4 { ctx.intent = .edit(selection: f[3]) }   // app, lang, instruction, selection
            ctx.windowTitle = f[0]
            ctx.screenshotJPEG = shot
            let lang: Language = f[1] == "es" ? .spanish : .english
            let raw = glossary.applyHeardAs(f[2])
            let t0 = Date()
            do {
                let out = try await Cleanup.run(raw: raw, language: lang, context: ctx, glossary: glossary, config: config)
                print(String(format: "%.1fs", Date().timeIntervalSince(t0)) + " | " + f[2] + "\n     -> " + out)
            } catch {
                print("ERR | " + f[2] + " -> " + error.localizedDescription)
            }
        }
        done.signal()
    }
    done.wait()
    exit(0)
}

// Test: CACHAI_SPEED_TEST=/recording.wav (optional CACHAI_TEST_SHOT=/screenshot.jpg) times the
// steps after a dictation ends, the old way and the new way, with the real prompts. Exits.
if let wavPath = ProcessInfo.processInfo.environment["CACHAI_SPEED_TEST"] {
    let config = Store.loadConfig()
    let glossary = Glossary.load()
    let shot = ProcessInfo.processInfo.environment["CACHAI_TEST_SHOT"].flatMap { FileManager.default.contents(atPath: $0) }
    let wav = URL(fileURLWithPath: wavPath)
    let hint = glossary.whisperHint(for: .english)
    let done = DispatchSemaphore(value: 0)
    func time(_ label: String, _ f: () async throws -> String) async {
        let t0 = Date()
        let out = (try? await f()) ?? "(failed)"
        print(String(format: "%-34@ %.2fs  %@", label as NSString, Date().timeIntervalSince(t0), String(out.prefix(70))))
    }
    Task.detached {
        await time("whisper, model loaded each time") { try Transcriber.transcribe(wav: wav, language: .english, hint: hint, config: config) }
        WhisperServer.shared.start(config: config)
        for _ in 0..<60 where WhisperServer.shared.endpoint(model: config.whisperModel) == nil { try? await Task.sleep(for: .milliseconds(500)) }
        for i in 1...3 {
            await time("whisper, model kept loaded #\(i)") { try Transcriber.transcribe(wav: wav, language: .english, hint: hint, config: config) }
        }
        WhisperServer.shared.stop()
        var ctx = TargetContext(app: nil)
        ctx.windowTitle = "cmux"
        ctx.screenshotJPEG = shot
        let raw1 = "So basically I want to review the box office report today and then we can talk about the sales routing changes."
        let raw2 = "Okay so the numbers look right, let's push the release to next week please."
        var other = ctx; other.windowTitle = "Slack"   // a different screen, so the next one starts cold
        other.screenshotJPEG = ProcessInfo.processInfo.environment["CACHAI_TEST_SHOT2"].flatMap { FileManager.default.contents(atPath: $0) }
        _ = try? await Cleanup.run(raw: raw1, language: .english, context: other, glossary: glossary, config: config)
        await time("cleanup, read after recording") { try await Cleanup.run(raw: raw1, language: .english, context: ctx, glossary: glossary, config: config) }
        _ = try? await Cleanup.run(raw: raw1, language: .english, context: other, glossary: glossary, config: config)
        Cleanup.prefill(language: .english, context: ctx, glossary: glossary, config: config)
        try? await Task.sleep(for: .seconds(3))   // the user is talking
        await time("cleanup, read during recording") { try await Cleanup.run(raw: raw2, language: .english, context: ctx, glossary: glossary, config: config) }
        done.signal()
    }
    done.wait()
    exit(0)
}

// Test: CACHAI_RECORD_TEST=seconds records with the current settings, prints the file's length
// and loudness, and exits (checks voice processing and the chosen mic without pasting anything).
if let secs = ProcessInfo.processInfo.environment["CACHAI_RECORD_TEST"].flatMap(Double.init) {
    let rec = Recorder()
    var peak: Float = 0
    rec.onLevel = { peak = max(peak, $0) }
    do { try rec.start(config: Store.loadConfig()) } catch { print("start failed: \(error)"); exit(1) }
    RunLoop.main.run(until: Date().addingTimeInterval(secs))
    if let (url, seconds) = rec.stop() {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        print(String(format: "recorded %.1fs, %d bytes, peak level %.2f, file %@", seconds, size, peak, url.path))
    }
    exit(0)
}

// Build step: CACHAI_ICONSET=/dir writes the app icon PNGs for iconutil and exits.
if let dir = ProcessInfo.processInfo.environment["CACHAI_ICONSET"] {
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let name = scale == 1 ? "icon_\(size)x\(size).png" : "icon_\(size)x\(size)@2x.png"
            try? Glyph.appIconPNG(pixels: size * scale)?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
    }
    exit(0)
}

// Debug: CACHAI_DUMP_GLYPH=/path.png writes the menu bar icon at 8x and exits.
if let out = ProcessInfo.processInfo.environment["CACHAI_DUMP_GLYPH"] {
    let img = Glyph.menuBar(color: .black)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 144, pixelsHigh: 144, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 144, height: 144).fill()
    img.draw(in: NSRect(x: 0, y: 0, width: 144, height: 144))
    NSGraphicsContext.restoreGraphicsState()
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // the delegate switches to .regular when the Dock icon is on
if let tab = ProcessInfo.processInfo.environment["CACHAI_SHOW_SETTINGS"].flatMap(SettingsTab.init(rawValue:)) {
    DispatchQueue.main.async { SettingsWindow.show(tab: tab) }
}
if ProcessInfo.processInfo.environment["CACHAI_SHOW_ABOUT"] == "1" {
    DispatchQueue.main.async { AboutWindow.show() }
}
app.run()

/// CACHAI_TIMING=1 prints how long each step of starting a dictation takes.
enum Timing {
    private static var t0 = Date()
    private static let on = ProcessInfo.processInfo.environment["CACHAI_TIMING"] == "1"
    static func begin() { t0 = Date() }
    static func mark(_ label: String) {
        guard on else { return }
        FileHandle.standardError.write(Data(String(format: "cachai-timing %6.0f ms  %@\n", Date().timeIntervalSince(t0) * 1000, label).utf8))
    }
}
