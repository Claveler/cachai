import Foundation

/// Text with Markdown formatting (lists, bold, links) also goes on the clipboard as HTML, so apps
/// with rich text fields (Slack, Mail, Notes, Google Docs) paste real bullets and bold, while
/// terminals and plain fields take the Markdown text as it is.
enum RichText {
    /// True when the text has formatting worth sending as HTML: a list, bold, a link, code.
    static func hasFormatting(_ text: String) -> Bool {
        let lines = text.components(separatedBy: "\n")
        if lines.contains(where: { listItem($0) != nil }) { return true }
        return text.range(of: #"\*\*[^*\n]+\*\*|`[^`\n]+`|\[[^\]\n]+\]\([^)\s]+\)|~~[^~\n]+~~"#,
                          options: .regularExpression) != nil
    }

    /// The HTML for the text: lists become <ul>/<ol> (nested by indent), other lines paragraphs.
    static func html(_ text: String) -> String {
        var out = ""
        var open: [(ordered: Bool, indent: Int)] = []   // open lists, outermost first
        func closeLists(to indent: Int) {
            while let last = open.last, last.indent > indent {
                out += last.ordered ? "</li></ol>" : "</li></ul>"
                open.removeLast()
            }
        }
        var paragraph: [String] = []
        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            out += "<p>" + paragraph.map(inline).joined(separator: "<br>") + "</p>"
            paragraph = []
        }
        for line in text.components(separatedBy: "\n") {
            if let item = listItem(line) {
                flushParagraph()
                closeLists(to: item.indent)
                if let last = open.last, last.indent == item.indent {
                    if last.ordered == item.ordered {
                        out += "</li><li>"
                    } else {          // a bulleted list right after a numbered one at the same level
                        out += last.ordered ? "</li></ol>" : "</li></ul>"
                        open.removeLast()
                        out += (item.ordered ? "<ol>" : "<ul>") + "<li>"
                        open.append((item.ordered, item.indent))
                    }
                } else {               // a deeper level opens inside the current item
                    out += (item.ordered ? "<ol>" : "<ul>") + "<li>"
                    open.append((item.ordered, item.indent))
                }
                out += inline(item.text)
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty {
                flushParagraph()
                closeLists(to: -1)
            } else {
                closeLists(to: -1)
                paragraph.append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        flushParagraph()
        closeLists(to: -1)
        return "<meta charset=\"utf-8\">" + out
    }

    /// "- item", "* item", "• item" or "1. item" / "1) item", with its indent in spaces.
    private static func listItem(_ line: String) -> (indent: Int, ordered: Bool, text: String)? {
        let indent = line.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let rest = line.drop(while: { $0 == " " || $0 == "\t" })
        for bullet in ["- ", "* ", "• ", "◦ "] where rest.hasPrefix(bullet) {
            return (indent, false, String(rest.dropFirst(bullet.count)))
        }
        let digits = rest.prefix(while: \.isNumber)
        if !digits.isEmpty, digits.count <= 3 {
            let after = rest.dropFirst(digits.count)
            if after.hasPrefix(". ") || after.hasPrefix(") ") { return (indent, true, String(after.dropFirst(2))) }
        }
        return nil
    }

    /// Escapes the text and turns **bold**, *italic*, _italic_, ~~strike~~, `code` and [links](url) into tags.
    private static func inline(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        let rules: [(String, String)] = [
            (#"`([^`]+)`"#, "<code>$1</code>"),
            (#"\[([^\]]+)\]\(([^)\s]+)\)"#, "<a href=\"$2\">$1</a>"),
            (#"\*\*([^*]+)\*\*"#, "<b>$1</b>"),
            (#"~~([^~]+)~~"#, "<s>$1</s>"),
            (#"(?<![\w*])\*([^*\s][^*]*?)\*(?![\w*])"#, "<i>$1</i>"),
            (#"(?<!\w)_([^_\s][^_]*?)_(?!\w)"#, "<i>$1</i>"),
        ]
        for (pattern, template) in rules {
            s = s.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return s
    }
}
