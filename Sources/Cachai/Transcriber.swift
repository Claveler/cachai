import Foundation

/// Runs whisper.cpp's command-line tool on a WAV file. Runs locally; nothing leaves the Mac.
enum Transcriber {
    /// Phrases Whisper is known to invent on silence or noise.
    private static let hallucinations: Set<String> = [
        "thank you.", "thanks for watching!", "thank you for watching.", "you",
        "subtítulos realizados por la comunidad de amara.org", "gracias.", "gracias por ver el video.",
        "[blank_audio]", "[music]", "(music)",
    ]

    static func transcribe(wav: URL, language: Language, hint: String, config: Config) throws -> String {
        guard FileManager.default.isExecutableFile(atPath: config.whisperCLI) else {
            throw err("whisper-cli not found at \(config.whisperCLI). Run: brew install whisper-cpp")
        }
        guard FileManager.default.fileExists(atPath: config.whisperModel) else {
            throw err("Whisper model not found at \(config.whisperModel)")
        }
        // The loaded model, if the server is up: about 0.3 s instead of 1.6 s.
        if let text = try? WhisperServer.shared.transcribe(wav: wav, language: language, hint: hint,
                                                           model: config.whisperModel) {
            return tidy(text)
        }
        WhisperServer.shared.start(config: config)   // down or crashed: back for the next dictation
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: config.whisperCLI)
        proc.arguments = [
            "-m", config.whisperModel,
            "-f", wav.path,
            "-l", language.rawValue,
            "-t", "8",
            "-nt",          // no timestamps
            "-np",          // print only the result
            "--prompt", hint,
        ]
        let out = Pipe(), errPipe = Pipe()
        proc.standardOutput = out
        proc.standardError = errPipe
        try proc.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let msg = String(data: errData, encoding: .utf8)?.split(separator: "\n").last.map(String.init) ?? ""
            throw err("Whisper failed (\(proc.terminationStatus)): \(msg)")
        }
        return tidy(String(data: data, encoding: .utf8) ?? "")
    }

    /// One line of text, without what Whisper invents on silence.
    private static func tidy(_ output: String) -> String {
        let text = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if hallucinations.contains(text.lowercased()) { return "" }
        return text
    }

    /// Whisper often "hears" a closing "Thank you." in the silence after the last words. The live
    /// preview (Apple's recognizer) doesn't invent those: if its last words have no thanks in them,
    /// the closing thanks wasn't said. Without a live preview to compare, the text is kept.
    static func dropInventedThanks(_ raw: String, live: String) -> String {
        let pattern = #"(?i)\s*(thank you( so much| very much| for watching)?|thanks( for watching)?|(muchas )?gracias( por ver el video)?)[.!]?\s*$"#
        guard let range = raw.range(of: pattern, options: .regularExpression) else { return raw }
        let before = raw[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        // The whole text is the thanks, or the thanks isn't its own sentence ("...we thank you"):
        // leave it (the first case is handled by the hallucination list).
        guard let last = before.last, ".!?".contains(last) else { return raw }
        let liveWords = live.lowercased().split(whereSeparator: { !$0.isLetter }).suffix(6)
        guard !liveWords.isEmpty, !liveWords.contains(where: { $0.hasPrefix("thank") || $0 == "gracias" }) else { return raw }
        return before
    }

    private static func err(_ msg: String) -> NSError {
        NSError(domain: "Cachai", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}
