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
        let text = (String(data: data, encoding: .utf8) ?? "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if hallucinations.contains(text.lowercased()) { return "" }
        return text
    }

    private static func err(_ msg: String) -> NSError {
        NSError(domain: "Cachai", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}
