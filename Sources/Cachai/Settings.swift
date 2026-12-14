import Foundation
import Security

enum Language: String, Codable {
    case english = "en"
    case spanish = "es"

    var displayName: String { self == .english ? "English" : "Spanish" }
}

/// A global shortcut: a Carbon key code, Carbon modifier flags, and how to show it (e.g. "⌃⌥E").
/// The quick key. Stored by its raw value, as before.
enum TriggerKey: String, Codable, CaseIterable {
    case rightOption, globe, rightCommand

    var keyCode: Int {
        switch self {
        case .globe: 0x3F          // kVK_Function
        case .rightCommand: 0x36   // kVK_RightCommand
        case .rightOption: 0x3D    // kVK_RightOption
        }
    }
    var label: String {
        switch self {
        case .globe: "🌐"
        case .rightCommand: "Right ⌘"
        case .rightOption: "Right ⌥"
        }
    }
}

/// Where cleanup runs.
enum CleanupProvider: String, Codable {
    /// Ollama on this Mac.
    case ollama
    /// Anthropic's API (needs a key).
    case claude
}

/// When dictations to an AI agent get "Done means:" criteria.
enum PromptMode: String, Codable {
    case off
    /// In the apps listed in promptApps.
    case auto
    case always
}

extension Config {
    var triggerKeyCode: Int { triggerKey.keyCode }
    var triggerKeyLabel: String { triggerKey.label }
}

struct Shortcut: Codable, Equatable {
    var keyCode: Int
    var modifiers: UInt32
    var label: String

    static let english = Shortcut(keyCode: 14, modifiers: 4096 | 2048, label: "⌃⌥E")   // kVK_ANSI_E, control+option
    static let spanish = Shortcut(keyCode: 1, modifiers: 4096 | 2048, label: "⌃⌥S")    // kVK_ANSI_S
}

/// User settings, stored as JSON in ~/Library/Application Support/Cachai/config.json.
/// Missing keys fall back to the defaults below, so the file can stay short.
struct Config: Codable {
    var baseURL = "https://api.anthropic.com"
    var model = "claude-opus-5-5"
    /// "x-api-key" for Anthropic directly, "bearer" for gateways that want Authorization: Bearer.
    var authStyle = "x-api-key"
    var keychainService = "dictation-anthropic-key"
    /// Clean up the transcript with a language model (local Ollama by default, or Claude).
    var cleanupEnabled = true
    /// "ollama" (free, runs on this Mac) or "claude" (needs a key in the Keychain).
    var cleanupProvider = CleanupProvider.ollama
    var ollamaURL = "http://localhost:11434"
    /// An "instruct" model: the "thinking" editions reason before every answer and are far too slow.
    var ollamaModel = "qwen3-vl:4b-instruct"
    var sendScreenshot = true
    var sendFieldText = true
    var playSounds = true
    /// Light falls onto the text after a paste.
    var pasteAnimation = true
    /// Show Cachai in the Dock: click to start, click again to paste; right-click for a language.
    var showInDock = true
    var englishShortcut = Shortcut.english
    /// Watch the text box after a paste and learn from the user's corrections (stays on this Mac).
    var learnFromEdits = true
    /// A modifier key alone dictates in the last language used.
    var useGlobeKey = true
    /// "rightOption", "globe" or "rightCommand".
    var triggerKey = TriggerKey.rightOption
    /// How long the trigger key must be held alone before listening starts, in milliseconds.
    var triggerDelayMs = 180
    /// "new paragraph", "nueva línea"… said between sentences become breaks.
    var formatCommands = true
    /// Enforced style: applied to the final text by Cachai itself, every time.
    var styleNoEmDashes = true
    var styleNoOpeningMarks = true
    /// Prompt mode: when dictating to an AI agent, a task gets "Done means:" criteria.
    /// "auto" (only in the apps below), "always" or "off".
    var promptMode = PromptMode.off
    var promptApps = ["com.anthropic.claudefordesktop", "com.cmuxterm.app", "com.apple.Terminal",
                      "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
                      "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode"]
    var lastLanguage = Language.english
    /// Apple's voice processing (as in FaceTime): echo cancellation and background-noise suppression;
    /// also makes macOS offer Mic Mode (Voice Isolation) for Cachai.
    var reduceNoise = false
    /// A specific microphone's CoreAudio UID; empty = the system default.
    var inputDeviceUID = ""
    /// Keep the audio engine running so dictation starts instantly (macOS shows the orange mic dot).
    var keepMicReady = false
    var spanishShortcut = Shortcut.spanish
    /// How dark the floating bar is: 0 = fully see-through, 1 = solid.
    var overlayTint = 0.68
    var whisperCLI = "/opt/homebrew/bin/whisper-cli"
    var whisperModel = NSString(string: "~/dev/cachai/models/ggml-large-v3-turbo.bin").expandingTildeInPath

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? d.baseURL
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? d.model
        authStyle = try c.decodeIfPresent(String.self, forKey: .authStyle) ?? d.authStyle
        keychainService = try c.decodeIfPresent(String.self, forKey: .keychainService) ?? d.keychainService
        cleanupEnabled = try c.decodeIfPresent(Bool.self, forKey: .cleanupEnabled) ?? d.cleanupEnabled
        cleanupProvider = (try? c.decodeIfPresent(CleanupProvider.self, forKey: .cleanupProvider)) ?? d.cleanupProvider
        ollamaURL = try c.decodeIfPresent(String.self, forKey: .ollamaURL) ?? d.ollamaURL
        ollamaModel = try c.decodeIfPresent(String.self, forKey: .ollamaModel) ?? d.ollamaModel
        sendScreenshot = try c.decodeIfPresent(Bool.self, forKey: .sendScreenshot) ?? d.sendScreenshot
        sendFieldText = try c.decodeIfPresent(Bool.self, forKey: .sendFieldText) ?? d.sendFieldText
        playSounds = try c.decodeIfPresent(Bool.self, forKey: .playSounds) ?? d.playSounds
        pasteAnimation = try c.decodeIfPresent(Bool.self, forKey: .pasteAnimation) ?? d.pasteAnimation
        showInDock = try c.decodeIfPresent(Bool.self, forKey: .showInDock) ?? d.showInDock
        englishShortcut = try c.decodeIfPresent(Shortcut.self, forKey: .englishShortcut) ?? d.englishShortcut
        learnFromEdits = try c.decodeIfPresent(Bool.self, forKey: .learnFromEdits) ?? d.learnFromEdits
        useGlobeKey = try c.decodeIfPresent(Bool.self, forKey: .useGlobeKey) ?? d.useGlobeKey
        triggerKey = (try? c.decodeIfPresent(TriggerKey.self, forKey: .triggerKey)) ?? d.triggerKey
        triggerDelayMs = try c.decodeIfPresent(Int.self, forKey: .triggerDelayMs) ?? d.triggerDelayMs
        formatCommands = try c.decodeIfPresent(Bool.self, forKey: .formatCommands) ?? d.formatCommands
        styleNoEmDashes = try c.decodeIfPresent(Bool.self, forKey: .styleNoEmDashes) ?? d.styleNoEmDashes
        styleNoOpeningMarks = try c.decodeIfPresent(Bool.self, forKey: .styleNoOpeningMarks) ?? d.styleNoOpeningMarks
        promptMode = (try? c.decodeIfPresent(PromptMode.self, forKey: .promptMode)) ?? d.promptMode
        promptApps = try c.decodeIfPresent([String].self, forKey: .promptApps) ?? d.promptApps
        lastLanguage = (try? c.decodeIfPresent(Language.self, forKey: .lastLanguage)) ?? d.lastLanguage
        reduceNoise = try c.decodeIfPresent(Bool.self, forKey: .reduceNoise) ?? d.reduceNoise
        inputDeviceUID = try c.decodeIfPresent(String.self, forKey: .inputDeviceUID) ?? d.inputDeviceUID
        keepMicReady = try c.decodeIfPresent(Bool.self, forKey: .keepMicReady) ?? d.keepMicReady
        spanishShortcut = try c.decodeIfPresent(Shortcut.self, forKey: .spanishShortcut) ?? d.spanishShortcut
        overlayTint = try c.decodeIfPresent(Double.self, forKey: .overlayTint) ?? d.overlayTint
        whisperCLI = try c.decodeIfPresent(String.self, forKey: .whisperCLI) ?? d.whisperCLI
        whisperModel = try c.decodeIfPresent(String.self, forKey: .whisperModel) ?? d.whisperModel
    }
}

enum Store {
    static let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Cachai", isDirectory: true)
        // The app used to be called Dictate: carry its settings, glossary and history over.
        let old = base.appendingPathComponent("Dictate", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path), FileManager.default.fileExists(atPath: old.path) {
            try? FileManager.default.moveItem(at: old, to: dir)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static var configURL: URL { dir.appendingPathComponent("config.json") }
    static var glossaryURL: URL { dir.appendingPathComponent("glossary.md") }
    static var logURL: URL { dir.appendingPathComponent("history.log") }

    static func loadConfig() -> Config {
        if let data = try? Data(contentsOf: configURL),
           var config = try? JSONDecoder().decode(Config.self, from: data) {
            if config.whisperModel.contains("/dev/dictate/") {   // project folder was renamed
                config.whisperModel = config.whisperModel.replacingOccurrences(of: "/dev/dictate/", with: "/dev/cachai/")
                saveConfig(config)
            }
            return config
        }
        let config = Config()
        saveConfig(config)
        return config
    }

    static func saveConfig(_ config: Config) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(config) { try? data.write(to: configURL) }
    }

    static func ensureGlossary() {
        guard !FileManager.default.fileExists(atPath: glossaryURL.path) else { return }
        try? Glossary.seed.write(to: glossaryURL, atomically: true, encoding: .utf8)
    }

    /// Stores (or replaces) the Claude key in the login Keychain.
    @discardableResult
    static func saveAPIKey(_ key: String, service: String) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecAttrAccount as String] = NSUserName()
        add[kSecValueData as String] = Data(key.utf8)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func deleteAPIKey(service: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service] as CFDictionary)
    }

    static func readAPIKey(service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty
        else { return nil }
        return key
    }

    /// One line per dictation: what Whisper heard and what got pasted. Useful for growing the glossary.
    static func appendHistory(app: String, language: Language, raw: String, final: String, note: String?) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        var line = "[\(stamp)] \(language.rawValue) \(app)\n  heard: \(raw)\n  pasted: \(final)\n"
        if let note { line += "  note: \(note)\n" }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? line.write(to: logURL, atomically: true, encoding: .utf8)
        }
    }
}
