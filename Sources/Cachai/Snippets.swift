import Foundation

/// Say a phrase, paste a saved text: "my zoom link" → "https://zoom.us/j/…". Stored in
/// Application Support/Cachai/snippets.json and edited in Settings › Snippets.
struct Snippet: Codable, Identifiable, Equatable {
    var id = UUID()
    var trigger: String
    var text: String
}

enum Snippets {
    static var url: URL { Store.dir.appendingPathComponent("snippets.json") }

    static func load() -> [Snippet] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Snippet].self, from: data)) ?? []
    }

    static func save(_ snippets: [Snippet]) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        try? enc.encode(snippets).write(to: url)
    }

    /// The snippet whose phrase is the whole dictation ("my zoom link", "insert my zoom link",
    /// "pega mi firma"). Matching ignores case and punctuation.
    static func match(_ spoken: String) -> String? {
        func norm(_ s: String) -> String {
            s.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " }
                .split(separator: " ").joined(separator: " ")
        }
        var said = norm(spoken)
        for lead in ["insert ", "paste ", "inserta ", "pega ", "pon "] where said.hasPrefix(lead) {
            said = String(said.dropFirst(lead.count))
        }
        guard !said.isEmpty else { return nil }
        return load().first { !$0.trigger.isEmpty && norm($0.trigger) == said }?.text
    }
}
