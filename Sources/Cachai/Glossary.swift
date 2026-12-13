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
    /// "## Snippets" section: "- my zoom link: https://…" → saying "my zoom link" pastes the text.
    var snippets: [(trigger: String, text: String)] = []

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
            if section.hasPrefix("snippet") {
                let parts = body.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty { g.snippets.append((parts[0], parts[1])) }
                continue
            }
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

    /// The snippet whose trigger is the whole dictation ("my zoom link", "insert my zoom link",
    /// "pega mi firma"), matching ignores case and punctuation. "\n" in a snippet becomes a line break.
    func snippet(for spoken: String) -> String? {
        func norm(_ s: String) -> String {
            s.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " }
                .split(separator: " ").joined(separator: " ")
        }
        var said = norm(spoken)
        for lead in ["insert ", "paste ", "inserta ", "pega ", "pon "] where said.hasPrefix(lead) {
            said = String(said.dropFirst(lead.count))
        }
        guard let hit = snippets.first(where: { norm($0.trigger) == said }) else { return nil }
        return hit.text.replacingOccurrences(of: "\\n", with: "\n")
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

    ## Snippets
    # Say the phrase before the colon to paste the text after it ("\\n" for a new line). Examples:
    # - my zoom link: https://zoom.us/j/0000000000
    # - sign off: Thanks!\\nAndrés

    ## Style
    - No em dashes. Use commas, colons or separate sentences.
    - Spanish is Chilean: tú forms (puedes, tienes), never Argentine voseo (podés, tenés).
    - Spanish in chat apps: only the closing ? or !, never the opening ¿ or ¡.
    - Chat messages stay short and plain, like a person typing.
    """
}
