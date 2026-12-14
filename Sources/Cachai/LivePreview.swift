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

    /// Which engine this dictation's live words run on, with what it needs.
    private enum Backend {
        case none
        /// The newer engine's AnalyzerSession (type-erased so this file builds for older targets).
        case analyzer(AnyObject)
        case legacy(SFSpeechAudioBufferRecognitionRequest, SFSpeechRecognitionTask)
    }
    private var backend = Backend.none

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
            backend = .analyzer(s)
            return s.begin(languageName: language.displayName)
        }
        return startLegacy(language: language, hints: hints)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        switch backend {
        case .analyzer(let s):
            if #available(macOS 26, *) { (s as? AnalyzerSession)?.append(buffer) }
        case .legacy(let request, _):
            request.append(buffer)
        case .none:
            break
        }
    }

    func stop() {
        switch backend {
        case .analyzer(let s):
            if #available(macOS 26, *) { (s as? AnalyzerSession)?.stop() }
        case .legacy(let request, let task):
            request.endAudio()
            task.cancel()
        case .none:
            break
        }
        backend = .none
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
        let task = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            guard let text = result?.bestTranscription.formattedString else { return }
            DispatchQueue.main.async { self?.onText?(text) }
        }
        backend = .legacy(request, task)
        return nil
    }
}

/// One dictation's live words on the newer engine.
@available(macOS 26, *)
private final class AnalyzerSession: @unchecked Sendable {
    private let locale: Locale
    private let hints: [String]
    private let onText: (String) -> Void
    private var work: Task<Void, Never>?

    /// Where the microphone's audio goes once the engine is up.
    private final class Pipe {
        let format: AVAudioFormat
        let continuation: AsyncStream<AnalyzerInput>.Continuation
        let analyzer: SpeechAnalyzer
        var converter: AVAudioConverter?
        init(format: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation, analyzer: SpeechAnalyzer) {
            self.format = format; self.continuation = continuation; self.analyzer = analyzer
        }
    }
    /// Guarded by `lock`. All feeding happens under it, so early and live audio arrive in order and
    /// the converter is only ever used by one thread at a time.
    private enum Phase {
        /// The engine is starting: early audio waits here (up to 200 buffers, about 4 s).
        case starting(pending: [AVAudioPCMBuffer])
        case running(Pipe)
        case stopped
    }
    private let lock = NSLock()
    private var phase = Phase.starting(pending: [])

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
        let started: Bool = lock.withLock {
            guard case .starting(let pending) = phase else { return false }   // stopped meanwhile
            let pipe = Pipe(format: format, continuation: continuation, analyzer: analyzer)
            for b in pending { Self.feed(b, into: pipe) }
            phase = .running(pipe)
            return true
        }
        guard started else { return }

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
        lock.withLock {
            switch phase {
            case .starting(var pending):
                guard pending.count < 200 else { return }
                pending.append(buffer)
                phase = .starting(pending: pending)
            case .running(let pipe):
                Self.feed(buffer, into: pipe)
            case .stopped:
                break
            }
        }
    }

    /// Converts the microphone's audio to the engine's format and passes it on. Called with the lock held.
    private static func feed(_ buffer: AVAudioPCMBuffer, into pipe: Pipe) {
        let format = pipe.format
        if buffer.format == format {
            pipe.continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        if pipe.converter == nil || pipe.converter?.inputFormat != buffer.format {
            pipe.converter = AVAudioConverter(from: buffer.format, to: format)
        }
        guard let converter = pipe.converter else { return }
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
        if error == nil, out.frameLength > 0 { pipe.continuation.yield(AnalyzerInput(buffer: out)) }
    }

    func stop() {
        let pipe: Pipe? = lock.withLock {
            defer { phase = .stopped }
            if case .running(let pipe) = phase { return pipe }
            return nil
        }
        pipe?.continuation.finish()
        work?.cancel()
        if let analyzer = pipe?.analyzer { Task { await analyzer.cancelAndFinishNow() } }
    }
}
