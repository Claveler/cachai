import AVFoundation
import Speech

/// Live words while the user speaks, from Apple's speech recognizer, forced on-device
/// (no audio goes to Apple's servers). Only for feedback: the pasted text comes from Whisper.
final class LivePreview {
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    var onText: ((String) -> Void)?

    static func requestPermission() {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { _ in }
        }
    }

    static var authorized: Bool { SFSpeechRecognizer.authorizationStatus() == .authorized }

    /// Languages already warned about since launch.
    private static var warned: Set<Language> = []

    /// Returns why live words are unavailable, or nil when they started (or it was already said).
    func start(language: Language, hints: [String]) -> String? {
        guard Self.authorized else { return "Live words need Speech Recognition permission" }
        let locales = language == .english ? ["en-US", "en-GB"] : ["es-CL", "es-US", "es-MX", "es-ES"]
        guard let recognizer = locales.lazy
            .compactMap({ SFSpeechRecognizer(locale: Locale(identifier: $0)) })
            .first(where: { $0.isAvailable && $0.supportsOnDeviceRecognition })
        else {
            // Say it once per launch: after that the bar just shows no live words, quietly.
            guard !Self.warned.contains(language) else { return nil }
            Self.warned.insert(language)
            return "No live \(language.displayName) words yet (still downloading?)"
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

    func append(_ buffer: AVAudioPCMBuffer) {
        request?.append(buffer)
    }

    func stop() {
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }
}
