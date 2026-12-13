import Foundation

/// The glossary is a plain markdown file the user edits by hand.
/// Terms are lines starting with "- ", optionally followed by ": note for Claude".
/// Sections: "## Both languages", "## English", "## Spanish", "## Style".
struct Glossary {
    var both: [String] = []
    var english: [String] = []
    var spanish: [String] = []
    var full: String = ""
    /// "- Claude: heard as cloth, clod" means: replace "cloth" or "clod" with "Claude" in the transcript.
    var heardAs: [(wrong: String, right: String)] = []

    static func load() -> Glossary {
        let text = (try? String(contentsOf: Store.glossaryURL, encoding: .utf8)) ?? ""
        var g = Glossary(full: text)
        var section = ""
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") {
                section = line.dropFirst(3).lowercased()
                continue
            }
            guard line.hasPrefix("- ") else { continue }
            let body = String(line.dropFirst(2))
            let term = body.split(separator: ":", maxSplits: 1).first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? body
            guard !term.isEmpty else { continue }
            if let note = body.split(separator: ":", maxSplits: 1).dropFirst().first,
               let range = note.range(of: "heard as", options: .caseInsensitive) {
                let list = note[range.upperBound...].split(separator: ";").first ?? ""
                for wrong in list.split(separator: ",") {
                    let w = wrong.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"'.")))
                    if !w.isEmpty { g.heardAs.append((w, term)) }
                }
            }
            if section.hasPrefix("both") { g.both.append(term) }
            else if section.hasPrefix("english") { g.english.append(term) }
            else if section.hasPrefix("spanish") { g.spanish.append(term) }
        }
        return g
    }

    /// Whisper's initial prompt: a short, natural sentence listing terms.
    /// Whisper only reads roughly the last 224 tokens of it, so keep it bounded.
    func whisperHint(for language: Language) -> String {
        let terms = both + (language == .english ? english : spanish)
        var hint = language == .english
            ? "Work chat about "
            : "Conversación de trabajo sobre "
        hint += terms.joined(separator: ", ")
        hint += "."
        if hint.count > 700 { hint = String(hint.prefix(700)) }
        return hint
    }

    /// Fixes words Whisper reliably mishears, as listed with "heard as" in the glossary.
    func applyHeardAs(_ text: String) -> String {
        var out = text
        for (wrong, right) in heardAs {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: wrong) + "\\b"
            guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                              withTemplate: NSRegularExpression.escapedTemplate(for: right))
        }
        return out
    }

    /// Terms for Apple's live recognizer (contextual strings), used only for the on-screen preview.
    func previewHints(for language: Language) -> [String] {
        both + (language == .english ? english : spanish)
    }

    static let seed = """
    ## Both languages
    - Cachai
    - Claude: heard as cloth
    - GitHub
    - Slack
    - Jira

    ## English

    ## Spanish
    - cachai
    - al tiro
    - po
    - harto
    - fome
    - bacán
    - la pega
    - dale
    - acá

    ## Style
    - No em dashes. Use commas, colons or separate sentences.
    - Spanish is Chilean: tú forms (puedes, tienes), never Argentine voseo (podés, tenés).
    - Spanish in chat apps: only the closing ? or !, never the opening ¿ or ¡.
    - Chat messages stay short and plain, like a person typing.
    """
}
