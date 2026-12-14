import Foundation

/// Writing style. Two kinds of rule:
/// - enforced: simple text changes Cachai applies to the final text itself, every time (the model
///   can ignore an instruction; these can't be ignored);
/// - guidance: free-form rules handed to the cleanup model (Application Support/Cachai/style.md).
enum Style {
    static var url: URL { Store.dir.appendingPathComponent("style.md") }

    static let defaultGuidance = """
    ## All languages
    - Chat messages stay short and plain, like a person typing.

    ## English

    ## Spanish
    """

    /// The guidance rules, one per line. Moves an old "## Style" section out of the glossary once.
    static func guidance() -> String {
        if let text = try? String(contentsOf: url, encoding: .utf8) { return text }
        var rules = defaultGuidance
        let glossaryURL = Store.glossaryURL
        if var glossary = try? String(contentsOf: glossaryURL, encoding: .utf8),
           let start = glossary.range(of: "## Style") {
            let rest = glossary[start.upperBound...]
            let end = rest.range(of: "\n## ")?.lowerBound ?? glossary.endIndex
            let moved = glossary[start.upperBound..<end]
                .split(separator: "\n").map(String.init)
                .filter { $0.hasPrefix("- ") && !$0.lowercased().contains("em dash") && !$0.contains("¿") }
            if !moved.isEmpty { rules = moved.joined(separator: "\n") }
            glossary.removeSubrange(start.lowerBound..<end)
            try? glossary.trimmingCharacters(in: .whitespacesAndNewlines).appending("\n")
                .write(to: glossaryURL, atomically: true, encoding: .utf8)
        }
        try? rules.write(to: url, atomically: true, encoding: .utf8)
        return rules
    }

    /// The guidance for one language: lines before any heading and under "## All languages", plus
    /// the section for the spoken language ("## English" / "## Spanish"). A small model follows a
    /// short, relevant list better than all of it.
    static func guidance(for language: Language) -> String {
        var keep = true
        var out: [String] = []
        for line in guidance().components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces).lowercased()
            if t.hasPrefix("## ") {
                let name = t.dropFirst(3)
                keep = name.hasPrefix("all") || name.hasPrefix(language == .english ? "english" : "spanish")
                    || (language == .spanish && name.hasPrefix("español"))
                continue
            }
            if keep && !t.isEmpty { out.append(line) }
        }
        return out.joined(separator: "\n")
    }

    static func saveGuidance(_ text: String) { try? text.write(to: url, atomically: true, encoding: .utf8) }

    /// The enforced rules, on the final text.
    static func enforce(_ text: String, config: Config) -> String {
        var out = text
        if config.styleNoEmDashes {
            // "a — b", "a—b", "a – b" (en dash used as a dash) → "a, b"
            for pattern in ["\\s*—\\s*", "\\s+–\\s+"] {
                out = out.replacingOccurrences(of: pattern, with: ", ", options: .regularExpression)
            }
            out = out.replacingOccurrences(of: ",,", with: ",")
                .replacingOccurrences(of: ", .", with: ".")
        }
        if config.styleNoOpeningMarks {
            out = out.replacingOccurrences(of: "¿", with: "").replacingOccurrences(of: "¡", with: "")
        }
        return out
    }
}
