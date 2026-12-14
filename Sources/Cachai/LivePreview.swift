import AVFoundation
import Speech

/// Live words while the user speaks, on-device only (no audio goes to Apple's servers). Only for
/// feedback: the pasted text comes from Whisper.
///
/// On macOS 26 it uses Apple's newer speech engine (SpeechAnalyzer), which lets Cachai download a
/// language's model itself. Older macOS uses SFSpeechRecognizer, whose models only arrive through
/// System Settings › Keyboard › Dictation.
final class LivePreview {
    var onText: ((String) -> Void)?

    // Older engine
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    // Newer engine (type-erased so this file builds for older targets)
    private var session: AnyObject?

    static func requestPermission() {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { _ in }
        }
    }

    static var authorized: Bool { SFSpeechRecognizer.authorizationStatus() == .authorized }

    static func localeID(_ language: Language) -> String { language == .english ? "en-US" : "es-CL" }

    /// Returns a note for the bar when live words are unavailable, or nil when they started.
    func start(language: Language, hints: [String]) -> String? {
        if #available(macOS 26, *) {
            let s = AnalyzerSession(locale: Locale(identifier: Self.localeID(language)), hints: hints) { [weak self] text in
                DispatchQueue.main.async { self?.onText?(text) }
            }
            session = s
            return s.begin(languageName: language.displayName)
        }
        return startLegacy(language: language, hints: hints)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        if #available(macOS 26, *), let s = session as? AnalyzerSession {
            s.append(buffer)
            return
        }
        request?.append(buffer)
    }

    func stop() {
        if #available(macOS 26, *), let s = session as? AnalyzerSession { s.stop() }
        session = nil
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    /// Downloads the newer engine's model for a language in the background, if it's missing.
    static func prepare(_ language: Language) {
        if #available(macOS 26, *) {
            Task { await AnalyzerSession.install(locale: Locale(identifier: localeID(language))) }
        }
    }

    private func startLegacy(language: Language, hints: [String]) -> String? {
        guard Self.authorized else { return "Live words need Speech Recognition permission" }
        let locales = language == .english ? ["en-US", "en-GB"] : ["es-CL", "es-US", "es-MX", "es-ES"]
        guard let recognizer = locales.lazy
            .compactMap({ SFSpeechRecognizer(locale: Locale(identifier: $0)) })
            .first(where: { $0.isAvailable && $0.supportsOnDeviceRecognition })
        else {
            return "No live words: add \(language.displayName) in Keyboard › Dictation"
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        request.contextualStrings = Array(hints.prefix(100))
        task = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            guard let text = result?.bestTranscription.formattedString else { return }
            DispatchQueue.main.async { self?.onText?(text) }
        }
        self.request = request
        return nil
    }
}

/// One dictation's live words on the newer engine.
@available(macOS 26, *)
private final class AnalyzerSession: @unchecked Sendable {
    private let locale: Locale
    private let hints: [String]
    private let onText: (String) -> Void
    private let lock = NSLock()
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var format: AVAudioFormat?
    private var pending: [AVAudioPCMBuffer] = []
    private var analyzer: SpeechAnalyzer?
    private var work: Task<Void, Never>?
    private var stopped = false

    init(locale: Locale, hints: [String], onText: @escaping (String) -> Void) {
        self.locale = locale
        self.hints = hints
        self.onText = onText
    }

    static func installed(_ locale: Locale) async -> Bool {
        let id = locale.identifier(.bcp47)
        return await SpeechTranscriber.installedLocales.contains { $0.identifier(.bcp47) == id }
    }

    static func install(locale: Locale) async {
        guard !(await installed(locale)) else { return }
        let t = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if let request = try? await AssetInventory.assetInstallationRequest(supporting: [t]) {
            try? await request.downloadAndInstall()
        }
    }

    /// Starts in the background. Returns a note when the language isn't on this Mac yet (it is
    /// downloaded now, for the next dictation).
    func begin(languageName: String) -> String? {
        let ready = installedNow()
        if !ready {
            Task { await Self.install(locale: locale) }
            return "Getting \(languageName) live words ready, next time they'll show"
        }
        work = Task { await run() }
        return nil
    }

    private func installedNow() -> Bool {
        let sem = DispatchSemaphore(value: 0)
        var result = false
        Task { result = await Self.installed(locale); sem.signal() }
        return sem.wait(timeout: .now() + 0.3) == .success && result
    }

    private func run() async {
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { return }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        if !hints.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = Array(hints.prefix(100))
            try? await analyzer.setContext(context)
        }
        let queued: [AVAudioPCMBuffer]? = lock.withLock {
            if stopped { return nil }
            self.format = format
            self.continuation = continuation
            self.analyzer = analyzer
            defer { pending = [] }
            return pending
        }
        guard let queued else { return }
        for b in queued { feed(b) }

        let results = Task {
            var finalized = ""
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    if result.isFinal {
                        finalized += text
                        onText(finalized.trimmingCharacters(in: .whitespaces))
                    } else {
                        onText((finalized + text).trimmingCharacters(in: .whitespaces))
                    }
                }
            } catch {}
        }
        try? await analyzer.start(inputSequence: stream)
        _ = await results.value
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        if stopped { lock.unlock(); return }
        if format == nil {
            if pending.count < 200 { pending.append(buffer) }
            lock.unlock()
            return
        }
        lock.unlock()
        feed(buffer)
    }

    /// Converts the microphone's audio to the engine's format and passes it on.
    private func feed(_ buffer: AVAudioPCMBuffer) {
        guard let format, let continuation else { return }
        if buffer.format == format {
            continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
        }
        guard let converter else { return }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: out)) }
    }

    func stop() {
        lock.lock()
        stopped = true
        let continuation = self.continuation
        let analyzer = self.analyzer
        lock.unlock()
        continuation?.finish()
        work?.cancel()
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
    }
}
