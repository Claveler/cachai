import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

/// Holds the config while the Settings window is open; every change is saved at once
/// and handed to the app so shortcuts, the Dock icon and the model apply immediately.
final class SettingsModel: ObservableObject {
    @Published var config: Config { didSet { if config != oldValue { Store.saveConfig(config); onChange(config) } } }
    @Published var glossary: String { didSet { try? glossary.write(to: Store.glossaryURL, atomically: true, encoding: .utf8) } }
    @Published var ollamaModels: [String] = []
    @Published var ollamaError: String?
    @Published var hasKey: Bool
    @Published var openAtLogin: Bool
    @Published var recordingShortcut: Language?
    @Published var permissionsTick = 0
    @Published var tab: SettingsTab = .general
    @Published var keyDraft = ""
    @Published var search = ""
    @Published var snippets: [Snippet] = Snippets.load() { didSet { if snippets != oldValue { Snippets.save(snippets) } } }
    @Published var editingSnippet: UUID?
    @Published var styleGuidance: String = Style.guidance() { didSet { if styleGuidance != oldValue { Style.saveGuidance(styleGuidance) } } }
    @Published var downloadLabel = ""
    @Published var learned: [LearnedFix] = Learning.loadFixes()
    @Published var microphones: [InputDevice] = AudioDevices.inputs()
    @Published var micMode = AudioDevices.micModeName

    func removeLearned(_ fix: LearnedFix) {
        learned.removeAll { $0.id == fix.id }
        Learning.saveFixes(learned)
    }
    /// The key monitor while a shortcut field is listening.
    var shortcutMonitor: Any?

    var onChange: (Config) -> Void = { _ in }
    var suspendShortcuts: (Bool) -> Void = { _ in }

    init() {
        let config = Store.loadConfig()
        self.config = config
        glossary = (try? String(contentsOf: Store.glossaryURL, encoding: .utf8)) ?? ""
        hasKey = Store.readAPIKey(service: config.keychainService) != nil
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    func loadOllamaModels() {
        guard let url = URL(string: config.ollamaURL + "/api/tags") else { return }
        URLSession.shared.dataTask(with: url) { data, _, error in
            let names = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["models"]
                         as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
            DispatchQueue.main.async {
                self.ollamaModels = names.sorted()
                self.ollamaError = error != nil ? "Ollama isn't running (brew services start ollama)"
                    : names.isEmpty ? "No models downloaded yet" : nil
            }
        }.resume()
    }

    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSSound.beep()
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    func saveKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Store.saveAPIKey(trimmed, service: config.keychainService)
        hasKey = Store.readAPIKey(service: config.keychainService) != nil
    }

    func removeKey() {
        Store.deleteAPIKey(service: config.keychainService)
        hasKey = false
    }
}

extension Config: Equatable {
    static func == (a: Config, b: Config) -> Bool {
        (try? JSONEncoder().encode(a)) == (try? JSONEncoder().encode(b))
    }
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, permissions, shortcuts, microphone, snippets, cleanup, style, prompt, glossary
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .permissions: return "Permissions"
        case .shortcuts: return "Shortcuts"
        case .microphone: return "Microphone"
        case .snippets: return "Snippets"
        case .cleanup: return "Cleanup"
        case .style: return "Writing Style"
        case .prompt: return "Prompt Mode"
        case .glossary: return "Glossary"
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .permissions: return "lock.shield"
        case .shortcuts: return "keyboard"
        case .microphone: return "mic"
        case .snippets: return "text.badge.plus"
        case .cleanup: return "wand.and.stars"
        case .style: return "textformat"
        case .prompt: return "text.badge.checkmark"
        case .glossary: return "character.book.closed"
        }
    }

    /// Extra words the sidebar search matches.
    var keywords: String {
        switch self {
        case .general: return "dock login sounds history"
        case .permissions: return "accessibility screen recording microphone speech"
        case .shortcuts: return "key option globe fn hold english spanish hotkey"
        case .microphone: return "noise voice isolation airpods headset mic mode"
        case .snippets: return "phrase paste saved text link signature template"
        case .cleanup: return "ollama claude model key screenshot engine"
        case .style: return "em dash punctuation spanish chilean rules tone"
        case .prompt: return "agent done means terminal cmux"
        case .glossary: return "terms words learned edits heard as"
        }
    }

    static let groups: [(String, [SettingsTab])] = [
        ("General", [.general, .permissions]),
        ("Dictation", [.shortcuts, .microphone, .snippets]),
        ("Cleanup", [.cleanup, .style, .prompt, .glossary]),
    ]
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { Optional(model.tab) }, set: { if let t = $0 { model.tab = t } })) {
                ForEach(SettingsTab.groups, id: \.0) { group in
                    let items = group.1.filter(matches)
                    if !items.isEmpty {
                        Section(group.0) {
                            ForEach(items) { tab in
                                Label(tab.title, systemImage: tab.icon)
                                    .listItemTint(.monochrome)   // grey icons, like cmux; selection stays accent
                                    .tag(tab)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $model.search, placement: .sidebar, prompt: "Search")
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 260)
        } detail: {
            detail
                .navigationTitle(model.tab.title)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(minWidth: 780, minHeight: 520)
    }

    private func matches(_ tab: SettingsTab) -> Bool {
        let q = model.search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty || (tab.title + " " + tab.keywords).lowercased().contains(q)
    }

    @ViewBuilder private var detail: some View {
        switch model.tab {
        case .general: GeneralTab(model: model)
        case .permissions: PermissionsTab(model: model)
        case .shortcuts: ShortcutsTab(model: model)
        case .microphone: MicrophoneTab(model: model)
        case .snippets: SnippetsTab(model: model)
        case .cleanup: CleanupTab(model: model)
        case .style: StyleTab(model: model)
        case .prompt: PromptTab(model: model)
        case .glossary: GlossaryTab(model: model)
        }
    }
}

// MARK: General

struct GeneralTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("Show in Dock", isOn: $model.config.showInDock)
                Toggle("Open at login", isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }))
                Toggle("Play sounds", isOn: $model.config.playSounds)
                Toggle("Animate the text as it lands", isOn: $model.config.pasteAnimation)
            }
            Section("History") {
                LabeledContent("What Whisper heard and what was pasted") {
                    HStack {
                        Button("Open") { NSWorkspace.shared.open(Store.logURL) }
                        Button("Clear…") { clearHistory() }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func clearHistory() {
        let alert = NSAlert()
        alert.messageText = "Clear the dictation history?"
        alert.informativeText = "This deletes the log of everything you've dictated. It can't be undone."
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            try? "".write(to: Store.logURL, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: Shortcuts

struct ShortcutsTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("One key for the last language used", isOn: $model.config.useGlobeKey)
                Picker("Key", selection: $model.config.triggerKey) {
                    Text("Right ⌥ Option").tag(TriggerKey.rightOption)
                    Text("🌐 Globe (fn)").tag(TriggerKey.globe)
                    Text("Right ⌘ Command").tag(TriggerKey.rightCommand)
                }
                .disabled(!model.config.useGlobeKey)
                LabeledContent("Hold to talk after") {
                    HStack {
                        Slider(value: Binding(get: { Double(model.config.triggerDelayMs) },
                                              set: { model.config.triggerDelayMs = Int(($0 / 10).rounded() * 10) }),
                               in: 60...400)
                            .frame(width: 180)
                        Text("\(model.config.triggerDelayMs) ms").monospacedDigit().frame(width: 56, alignment: .trailing)
                    }
                }
                .disabled(!model.config.useGlobeKey)
            } header: {
                Text("Quick key")
            } footer: {
                Text(model.config.triggerKey == .globe
                     ? "Shorter starts sooner. Set System Settings › Keyboard › \"Press 🌐 key to\" to Do Nothing."
                     : "Only for holding the key: how long a hold takes to count as talking. A tap starts right away. Longer keeps ⌥ combos (ñ, é) safe.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                LabeledContent("English") { ShortcutField(model: model, language: .english) }
                LabeledContent("Spanish") { ShortcutField(model: model, language: .spanish) }
            } header: {
                Text("Languages")
            } footer: {
                Text("Hold to talk, or tap to start and tap again. Enter pastes, Esc cancels.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Snippets

struct SnippetsTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                if model.snippets.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "text.badge.plus").font(.system(size: 28)).foregroundStyle(.secondary)
                        Text("No snippets yet").font(.headline)
                        Text("Save a link, a signature or a reply you type often, then paste it by saying its phrase.")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("New snippet") { add() }.padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                }
                ForEach($model.snippets) { $snippet in
                    if model.editingSnippet == snippet.id {
                        SnippetEditor(snippet: $snippet,
                                      onDone: { model.editingSnippet = nil },
                                      onDelete: { model.snippets.removeAll { $0.id == snippet.id }; model.editingSnippet = nil })
                    } else {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(snippet.trigger.isEmpty ? "Untitled" : "“\(snippet.trigger)”")
                                    .fontWeight(.medium)
                                    .foregroundStyle(snippet.trigger.isEmpty ? .secondary : .primary)
                                Text(snippet.text.isEmpty ? "Nothing to paste yet"
                                     : snippet.text.replacingOccurrences(of: "\n", with: "  ⏎  "))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                        .onTapGesture { model.editingSnippet = snippet.id }
                    }
                }
            } header: {
                HStack {
                    Text("Say a phrase, paste a saved text")
                    Spacer()
                    if !model.snippets.isEmpty {
                        Button { add() } label: { Label("New snippet", systemImage: "plus") }
                            .buttonStyle(.borderless)
                    }
                }
            } footer: {
                Text("Dictate just the phrase, or \"insert\" and the phrase, and Cachai pastes the text exactly, with no cleanup.")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Toggle("Spoken formatting commands", isOn: $model.config.formatCommands)
                LabeledContent("Paragraph break", value: "“new paragraph”, “nuevo párrafo”, “punto y aparte”")
                LabeledContent("Line break", value: "“new line”, “nueva línea”, “punto y seguido”")
            } header: {
                Text("Formatting by voice")
            } footer: {
                Text("Say them between sentences, on their own: \"…that's the plan. New paragraph. Next…\". Inside a sentence (\"a new paragraph in the contract\") they stay as words.")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .onAppear { model.snippets = Snippets.load() }
    }

    private func add() {
        let new = Snippet(trigger: "", text: "")
        model.snippets.append(new)
        model.editingSnippet = new.id
    }
}

/// One snippet open for editing, in place in the list.
struct SnippetEditor: View {
    @Binding var snippet: Snippet
    let onDone: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("When I say").font(.caption).foregroundStyle(.secondary)
                TextField("", text: $snippet.trigger, prompt: Text("my zoom link"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Paste").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $snippet.text)
                    .font(.body)
                    .frame(height: 76)
                    .padding(4)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            }
            HStack {
                Button("Delete", role: .destructive, action: onDelete)
                Spacer()
                Button("Done", action: onDone).keyboardShortcut(.defaultAction)
            }
        }
        .padding(.vertical, 6)
    }
}

// MARK: Writing style

struct StyleTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $model.config.styleNoEmDashes) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("No em dashes")
                        Text("“pre-read — it might” becomes “pre-read, it might”.").font(.callout).foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $model.config.styleNoOpeningMarks) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("No opening ¿ or ¡")
                        Text("“¿Puedes revisarlo?” becomes “Puedes revisarlo?”.").font(.callout).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Always applied")
            } footer: {
                Text("Cachai applies these to the final text itself, every time, so they hold even when the model forgets.")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                TextEditor(text: $model.styleGuidance)
                    .font(.system(size: 13))
                    .frame(height: 300)
            } header: {
                Text("Guidance for the cleanup model")
            } footer: {
                Text("One rule per line, starting with \"- \", under \"## All languages\", \"## English\" or \"## Spanish\". The model gets the general rules plus the ones for the language you're speaking. Saved as you type.")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .onAppear { model.styleGuidance = Style.guidance() }
    }
}

// MARK: Microphone

struct MicrophoneTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Picker("Microphone", selection: $model.config.inputDeviceUID) {
                    Text("System default").tag("")
                    ForEach(model.microphones) { Text($0.name).tag($0.uid) }
                    if !model.config.inputDeviceUID.isEmpty && !model.microphones.contains(where: { $0.uid == model.config.inputDeviceUID }) {
                        Text("Not connected").tag(model.config.inputDeviceUID)
                    }
                }
                Toggle(isOn: $model.config.keepMicReady) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Keep microphone ready")
                        Text("Dictation starts instantly. macOS shows its orange mic dot while Cachai runs; nothing is kept between dictations.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Toggle("Reduce background noise", isOn: $model.config.reduceNoise)
                LabeledContent("Mic mode") {
                    HStack {
                        Text(model.micMode).foregroundStyle(.secondary)
                        Button("Change…") { AudioDevices.showMicModes() }
                    }
                }
                .disabled(!model.config.reduceNoise)
            } footer: {
                Text("Busy office: choose Voice Isolation and a mic near your mouth.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            model.microphones = AudioDevices.inputs()
            model.micMode = AudioDevices.micModeName
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.microphones = AudioDevices.inputs()
            model.micMode = AudioDevices.micModeName
        }
    }
}

/// Click, then press the new key combination (at least one of ⌃ ⌥ ⌘). Esc keeps the old one.
struct ShortcutField: View {
    @ObservedObject var model: SettingsModel
    let language: Language

    private var current: Shortcut {
        language == .english ? model.config.englishShortcut : model.config.spanishShortcut
    }
    private var isRecording: Bool { model.recordingShortcut == language }

    var body: some View {
        Button(isRecording ? "Press keys…" : current.label) { isRecording ? stop() : begin() }
            .frame(minWidth: 110)
            .onDisappear { stop() }
    }

    private func begin() {
        model.recordingShortcut = language
        model.suspendShortcuts(true)
        model.shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == UInt16(kVK_Escape) { stop(); return nil }
            let flags = event.modifierFlags.intersection([.control, .option, .command, .shift])
            guard !flags.intersection([.control, .option, .command]).isEmpty else { NSSound.beep(); return nil }
            var carbon: UInt32 = 0
            if flags.contains(.control) { carbon |= UInt32(controlKey) }
            if flags.contains(.option) { carbon |= UInt32(optionKey) }
            if flags.contains(.command) { carbon |= UInt32(cmdKey) }
            if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
            var label = ""
            if flags.contains(.control) { label += "⌃" }
            if flags.contains(.option) { label += "⌥" }
            if flags.contains(.shift) { label += "⇧" }
            if flags.contains(.command) { label += "⌘" }
            label += Self.keyName(event)
            let shortcut = Shortcut(keyCode: Int(event.keyCode), modifiers: carbon, label: label)
            let other = language == .english ? model.config.spanishShortcut : model.config.englishShortcut
            if shortcut.keyCode == other.keyCode && shortcut.modifiers == other.modifiers { NSSound.beep(); return nil }
            if language == .english { model.config.englishShortcut = shortcut } else { model.config.spanishShortcut = shortcut }
            stop()
            return nil
        }
    }

    private func stop() {
        guard model.recordingShortcut == language else { return }
        if let monitor = model.shortcutMonitor { NSEvent.removeMonitor(monitor) }
        model.shortcutMonitor = nil
        do {
            model.recordingShortcut = nil
            model.suspendShortcuts(false)
        }
    }

    private static func keyName(_ event: NSEvent) -> String {
        switch Int(event.keyCode) {
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        default:
            // Function-key codes aren't in order (F1 is 122, F2 is 120…), so look them up.
            let functionKeys: [Int: String] = [
                kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
                kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
                kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17",
                kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
            ]
            if let name = functionKeys[Int(event.keyCode)] { return name }
            let chars = event.charactersIgnoringModifiers?.uppercased() ?? ""
            return chars.isEmpty ? "Key \(event.keyCode)" : chars
        }
    }
}

// MARK: Cleanup

struct CleanupTab: View {
    @ObservedObject var model: SettingsModel

    private let claudeModels = ["claude-haiku-5-5", "claude-sonnet-5-5", "claude-opus-5-5"]

    var body: some View {
        Form {
            Section {
                Toggle("Clean up the transcript", isOn: $model.config.cleanupEnabled)
                Text("Fixes names and jargon, removes filler words, keeps only your corrections, and fits the text to the app you're in. Off: Cachai pastes exactly what Whisper heard.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Where it runs") {
                Picker("Engine", selection: $model.config.cleanupProvider) {
                    Text("On this Mac (free, private)").tag(CleanupProvider.ollama)
                    Text("Claude (needs a key)").tag(CleanupProvider.claude)
                }
                .pickerStyle(.radioGroup)
                if model.config.cleanupProvider == .claude {
                    Picker("Model", selection: $model.config.model) {
                        ForEach(claudeModels + (claudeModels.contains(model.config.model) ? [] : [model.config.model]), id: \.self) { Text($0) }
                    }
                    if model.hasKey {
                        LabeledContent("API key") {
                            HStack { Text("Saved in Keychain").foregroundStyle(.secondary); Button("Remove") { model.removeKey() } }
                        }
                    } else {
                        LabeledContent("API key") {
                            HStack {
                                SecureField("Paste your key", text: $model.keyDraft).frame(width: 220)
                                Button("Save") { model.saveKey(model.keyDraft); model.keyDraft = "" }.disabled(model.keyDraft.isEmpty)
                            }
                        }
                    }
                    Text("Your words, the app name and (if on) a screenshot are sent to Anthropic.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Picker("Model", selection: $model.config.ollamaModel) {
                        ForEach(model.ollamaModels + (model.ollamaModels.contains(model.config.ollamaModel) ? [] : [model.config.ollamaModel]), id: \.self) { Text($0) }
                    }
                    if !model.downloadLabel.isEmpty && model.downloadLabel != "Model ready" {
                        Text(model.downloadLabel + ". It keeps going in the background and resumes after sleep or a lost connection.")
                            .font(.callout).foregroundStyle(.orange)
                    } else if let err = model.ollamaError {
                        Text(err).font(.callout).foregroundStyle(.orange)
                    } else {
                        Text("Runs in Ollama on this Mac. Nothing leaves your computer.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(!model.config.cleanupEnabled)
            Section("Context it can see") {
                Toggle("A screenshot of the window you're typing in", isOn: $model.config.sendScreenshot)
                Toggle("The text already in the box", isOn: $model.config.sendFieldText)
            }
            .disabled(!model.config.cleanupEnabled)
        }
        .formStyle(.grouped)
        .onAppear { model.loadOllamaModels() }
    }
}

struct PromptTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("Prompt mode", isOn: Binding(get: { model.config.promptMode != .off },
                                                    set: { model.config.promptMode = $0 ? .auto : .off }))
                if model.config.promptMode != .off {
                    Picker("Use it", selection: $model.config.promptMode) {
                        Text("In these apps").tag(PromptMode.auto)
                        Text("Everywhere").tag(PromptMode.always)
                    }
                }
                Text("A task (\"fix the login bug\") gets a \"Done means:\" list of 2 to 3 checkable criteria, so the agent knows when it's finished. Questions, answers and approvals stay as they are.")
                    .font(.callout).foregroundStyle(.secondary)
                if model.config.promptMode == .auto {
                    // Apps not installed stay in the list (they work once installed) but aren't shown.
                    ForEach(model.config.promptApps.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil },
                            id: \.self) { id in
                        HStack {
                            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                                    .resizable().frame(width: 18, height: 18)
                            }
                            Text(Self.appName(id))
                            Spacer()
                            Button { model.config.promptApps.removeAll { $0 == id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).help("Remove")
                        }
                    }
                    Button("Add app…") { addPromptApp() }
                }
            }
                    }
        .formStyle(.grouped)
        .disabled(!model.config.cleanupEnabled)
    }
}

extension PromptTab {
    static func appName(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID + " (not installed)" }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    func addPromptApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url,
              let id = Bundle(url: url)?.bundleIdentifier, !model.config.promptApps.contains(id) else { return }
        model.config.promptApps.append(id)
    }
}

// MARK: Glossary

struct GlossaryTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                TextEditor(text: $model.glossary)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(height: 280)   // scrolls inside, so the learned list stays in view
            } header: {
                Text("Your terms")
            } footer: {
                Text("One term per line, starting with \"- \". After a colon: a note for the cleanup, or \"heard as\" for words Whisper keeps getting wrong (\"- Claude: heard as cloth\"). Saved as you type.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Toggle("Learn from my edits", isOn: $model.config.learnFromEdits)
                if model.learned.isEmpty {
                    Text("Nothing yet. Fix a word after a paste and it shows up here; the same fix twice becomes a rule.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(model.learned.sorted { $0.count > $1.count }) { fix in
                        HStack {
                            Text("\(fix.wrong)  →  \(fix.right)")
                            Spacer()
                            Text(fix.isRule ? (fix.replaceDirectly ? "Always fixed" : "Hint for cleanup") : "Seen once")
                                .foregroundStyle(fix.isRule ? .primary : .secondary)
                            Text("×\(fix.count)").foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
                            Button { model.removeLearned(fix) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .help("Forget this fix")
                        }
                    }
                }
            } header: {
                Text("Learned from your edits")
            }
        }
        .formStyle(.grouped)
        .onAppear { model.learned = Learning.loadFixes() }
    }
}

// MARK: Permissions

struct PermissionsTab: View {
    @ObservedObject var model: SettingsModel
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                row("Microphone", "To hear you.", AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                    pane: "Privacy_Microphone") { Recorder.requestPermission { _ in model.permissionsTick += 1 } }
                row("Accessibility", "To paste, and to read the box you're typing in.", AXIsProcessTrusted(),
                    pane: "Privacy_Accessibility") {
                    _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                }
                row("Speech Recognition", "For the live words while you talk (stays on this Mac).", LivePreview.authorized,
                    pane: "Privacy_SpeechRecognition") { LivePreview.requestPermission() }
                row("Screen Recording", "For the screenshot the cleanup uses as context.", CGPreflightScreenCaptureAccess(),
                    pane: "Privacy_ScreenCapture") { CGRequestScreenCaptureAccess() }
            } footer: {
                Text("macOS asks again after Cachai is rebuilt under a new name. Changes show here within a couple of seconds.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
            }
            Section("Files") {
                LabeledContent("Whisper model", value: FileManager.default.fileExists(atPath: model.config.whisperModel) ? "✓ Installed" : "✗ Missing")
            }
        }
        .formStyle(.grouped)
        .id(model.permissionsTick)
        .onReceive(timer) { _ in model.permissionsTick += 1 }
    }

    private func row(_ title: String, _ why: String, _ granted: Bool, pane: String,
                     request: @escaping () -> Void) -> some View {
        LabeledContent {
            if granted {
                Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("Allow…") {
                    request()
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(why).font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: Window

enum SettingsWindow {
    private static var window: NSWindow?
    static let model = SettingsModel()

    static func show(tab: SettingsTab = .general) {
        model.config = Store.loadConfig()
        model.glossary = (try? String(contentsOf: Store.glossaryURL, encoding: .utf8)) ?? ""
        model.tab = tab
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.toolbarStyle = .unified
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SettingsView(model: model))
            w.setContentSize(NSSize(width: 860, height: 600))   // same size whichever page is open
            w.minSize = NSSize(width: 780, height: 520)
            w.setFrameAutosaveName("CachaiSettings")
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}
