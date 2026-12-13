import Foundation

/// Spoken formatting commands, applied to the transcript before cleanup:
/// "new paragraph" / "nuevo párrafo" / "punto y aparte" → a paragraph break,
/// "new line" / "nueva línea" / "punto y seguido" → a line break.
/// A command only counts when it stands on its own (Whisper writes it as its own little sentence:
/// "…the plan. New paragraph. Next…"), so "we need a new paragraph in the contract" stays as said.
enum FormatCommands {
    static let commands: [(phrases: [String], insert: String, period: Bool)] = [
        (["new paragraph", "nuevo párrafo", "nuevo parrafo"], "\n\n", false),
        (["punto y aparte"], "\n\n", true),
        (["new line", "nueva línea", "nueva linea"], "\n", false),
        (["punto y seguido"], "\n", true),
    ]

    static func apply(_ text: String) -> String {
        var out = text
        for command in commands {
            for phrase in command.phrases {
                // Start of text or end of a sentence/clause, the phrase, optional punctuation, then a
                // space or the end.
                // "punto y aparte" / "punto y seguido" are only ever dictation phrases: they count anywhere.
                let lead = command.period ? "(^|[.!?,;:]|\\b)" : "(^|[.!?,;:])"
                let pattern = lead + "\\s*" + NSRegularExpression.escapedPattern(for: phrase) + "[.!?,;:]*(?=\\s|$)\\s*"
                guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
                // A real line break in the template (an escaped "\\n" would come out as the letter n).
                let template = (command.period ? "." : "$1") + command.insert
                out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
            }
        }
        // Tidy: no doubled periods from "punto y aparte", and a capital letter after each break.
        out = out.replacingOccurrences(of: "..\n", with: ".\n")
        if out.hasPrefix(".") && out.dropFirst().hasPrefix("\n") { out.removeFirst() }
        var result = ""
        var capitalize = false
        for ch in out {
            if ch == "\n" { capitalize = true; result.append(ch); continue }
            if capitalize, ch.isLetter { result.append(contentsOf: ch.uppercased()); capitalize = false; continue }
            if !ch.isWhitespace { capitalize = false }
            result.append(ch)
        }
        return result
    }
}
