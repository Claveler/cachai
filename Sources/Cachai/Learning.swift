import AppKit
import ApplicationServices

/// Learning from the user's edits. After a paste, Cachai watches the same text box for a while and
/// compares what it pasted with what the user ends up with. Small fixes (a word or two) are kept:
/// - recent corrections go to the cleanup model as examples;
/// - a fix seen twice becomes a learned rule: replaced outright when the wrong word isn't a real
///   word ("Cachay"), or given to the cleanup model as a hint when it is ("clock" in "clock key").
/// Everything stays on this Mac, in corrections.jsonl and learned.json next to the glossary.

struct Correction: Codable {
    var date: Date
    var app: String
    var raw: String
    var pasted: String
    var final: String
}

struct LearnedFix: Codable, Identifiable, Equatable {
    var wrong: String
    var right: String
    var count: Int
    var lastSeen: Date
    var id: String { wrong.lowercased() + "→" + right }
    /// Two sightings make a rule.
    var isRule: Bool { count >= 2 }
    /// Safe to replace without context: the wrong side contains a word that isn't a real word.
    var replaceDirectly: Bool { Learning.hasMisspelling(wrong) }
}

enum Learning {
    static var correctionsURL: URL { Store.dir.appendingPathComponent("corrections.jsonl") }
    static var learnedURL: URL { Store.dir.appendingPathComponent("learned.json") }

    static func loadFixes() -> [LearnedFix] {
        guard let data = try? Data(contentsOf: learnedURL) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([LearnedFix].self, from: data)) ?? []
    }

    static func saveFixes(_ fixes: [LearnedFix]) {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(fixes).write(to: learnedURL)
    }

    static func recentCorrections(limit: Int) -> [Correction] {
        guard let text = try? String(contentsOf: correctionsURL, encoding: .utf8) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").suffix(limit).compactMap { try? dec.decode(Correction.self, from: Data($0.utf8)) }
    }

    /// Learned rules whose wrong side isn't a real word: replaced in the transcript before cleanup.
    static func applyDirectRules(_ text: String) -> String {
        var out = text
        for fix in loadFixes() where fix.isRule && fix.replaceDirectly {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: fix.wrong) + "\\b"
            guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                              withTemplate: NSRegularExpression.escapedTemplate(for: fix.right))
        }
        return out
    }

    /// Extra context for the cleanup model: learned hints and the latest real corrections.
    static func promptSection() -> String {
        let hints = loadFixes().filter { $0.isRule && !$0.replaceDirectly }
        let recent = recentCorrections(limit: 6)
        guard !hints.isEmpty || !recent.isEmpty else { return "" }
        var s = "\n\n<learned_from_user_edits>\nThe user corrected earlier dictations by hand. Apply the same fixes when the context matches."
        if !hints.isEmpty {
            s += "\nRecurring fixes (Whisper's words → what the user meant):\n"
            s += hints.prefix(20).map { "- \"\($0.wrong)\" → \"\($0.right)\"" }.joined(separator: "\n")
        }
        if !recent.isEmpty {
            s += "\nRecent corrections (what you produced → what the user changed it to):\n"
            s += recent.map { "- \"\($0.pasted)\" → \"\($0.final)\"" }.joined(separator: "\n")
        }
        return s + "\n</learned_from_user_edits>"
    }

    static func hasMisspelling(_ phrase: String) -> Bool {
        let checker = NSSpellChecker.shared
        for lang in ["en", "es"] {
            let range = checker.checkSpelling(of: phrase, startingAt: 0, language: lang, wrap: false,
                                              inSpellDocumentWithTag: 0, wordCount: nil)
            if range.location == NSNotFound { return false }   // all real words in one of the languages
        }
        return true
    }

    /// What one edit taught: fixes seen for the first time, and fixes that just became rules.
    struct Outcome {
        var noticed: [LearnedFix] = []
        var learned: [LearnedFix] = []
        var isEmpty: Bool { noticed.isEmpty && learned.isEmpty }
    }

    /// "Learn now" from the toast: make fixes seen once into rules straight away.
    static func promote(_ fixes: [LearnedFix]) -> [LearnedFix] {
        let ids = Set(fixes.map(\.id))
        var all = loadFixes()
        for i in all.indices where ids.contains(all[i].id) { all[i].count = max(all[i].count, 2) }
        saveFixes(all)
        return all.filter { ids.contains($0.id) }
    }

    /// Undo from the toast: forget these fixes and the correction they came from.
    static func forget(_ fixes: [LearnedFix], correctionFinal: String) {
        let ids = Set(fixes.map(\.id))
        saveFixes(loadFixes().filter { !ids.contains($0.id) })
        guard let text = try? String(contentsOf: correctionsURL, encoding: .utf8) else { return }
        var lines = text.split(separator: "\n").map(String.init)
        if let i = lines.lastIndex(where: { $0.contains(jsonEscaped(correctionFinal)) }) { lines.remove(at: i) }
        try? (lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")).write(to: correctionsURL, atomically: true, encoding: .utf8)
    }

    private static func jsonEscaped(_ s: String) -> String {
        let data = (try? JSONEncoder().encode(s)) ?? Data()
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    /// Records a correction if it is a small fix, and updates the learned fixes.
    @discardableResult
    static func record(app: String, raw: String, pasted: String, final: String) -> Outcome {
        var outcome = Outcome()
        let a = tokens(pasted), b = tokens(final)
        guard !a.isEmpty, !b.isEmpty, normJoin(a) != normJoin(b) else { return outcome }
        let hunks = replaceHunks(a, b)
        let changed = hunks.reduce(0) { $0 + max($1.0.count, $1.1.count) }
        // A fix, not a rewrite: at most a third of the words, and at most 6 of them.
        guard changed > 0, changed <= 6, Double(changed) <= Double(a.count) / 3 + 1 else { return outcome }

        let c = Correction(date: Date(), app: app, raw: raw, pasted: pasted, final: final)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        if var line = try? enc.encode(c) {
            line.append(0x0A)
            if let h = try? FileHandle(forWritingTo: correctionsURL) {
                h.seekToEndOfFile(); h.write(line); try? h.close()
            } else {
                try? line.write(to: correctionsURL)
            }
        }

        var fixes = loadFixes()
        for (wrongWords, rightWords) in hunks where (1...3).contains(wrongWords.count) && (1...3).contains(rightWords.count) {
            let wrong = wrongWords.map(stripPunct).joined(separator: " ")
            let right = rightWords.map(stripPunct).joined(separator: " ")
            guard !wrong.isEmpty, !right.isEmpty, wrong.lowercased() != right.lowercased() else { continue }
            if let i = fixes.firstIndex(where: { $0.wrong.lowercased() == wrong.lowercased() && $0.right == right }) {
                fixes[i].count += 1
                fixes[i].lastSeen = Date()
                if fixes[i].count == 2 { outcome.learned.append(fixes[i]) }
            } else {
                let fix = LearnedFix(wrong: wrong, right: right, count: 1, lastSeen: Date())
                fixes.append(fix)
                outcome.noticed.append(fix)
            }
        }
        saveFixes(fixes)
        return outcome
    }

    // MARK: word diff

    private static func tokens(_ s: String) -> [String] { s.split(whereSeparator: { $0.isWhitespace }).map(String.init) }
    private static func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
    private static func normJoin(_ t: [String]) -> String { t.map(norm).joined(separator: " ") }
    private static func stripPunct(_ s: String) -> String {
        s.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    /// Replaced spans between two word lists (deletions and insertions paired up between matches).
    static func replaceHunks(_ a: [String], _ b: [String]) -> [([String], [String])] {
        let na = a.map(norm), nb = b.map(norm)
        var lcs = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                lcs[i][j] = na[i] == nb[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        var hunks: [([String], [String])] = []
        var del: [String] = [], ins: [String] = []
        var i = 0, j = 0
        func flush() {
            if !del.isEmpty || !ins.isEmpty { hunks.append((del, ins)) }
            del = []; ins = []
        }
        while i < a.count || j < b.count {
            if i < a.count && j < b.count && na[i] == nb[j] {
                flush(); i += 1; j += 1
            } else if j < b.count && (i == a.count || lcs[i][j + 1] >= lcs[i + 1][j]) {
                ins.append(b[j]); j += 1
            } else {
                del.append(a[i]); i += 1
            }
        }
        flush()
        return hunks
    }
}

/// Watches what the user does with the text Cachai just pasted, by screenshot: every 1.5 s it reads
/// the app's window (ScreenText), finds the pasted text and notes how it reads now. A reading counts
/// only once two screenshots in a row agree, so a one-off misread can't teach a wrong fix. When the
/// user moves on (another app, the text sent or gone, 90 s), the last agreed reading goes to Learning.
final class EditWatcher {
    static let shared = EditWatcher()
    /// Called on the main thread when an edit taught Cachai something (for the toast).
    var onOutcome: (Learning.Outcome, String) -> Void = { _, _ in }

    private var timer: Timer?
    private var pid: pid_t = 0
    private var pasted = ""
    private var raw = ""
    private var appName = ""
    private var started = Date()
    private var awaySince: Date?
    private var lastReading: String?
    private var agreed: String?
    private var misses = 0
    private var reading = false

    func watch(app: NSRunningApplication?, before: String, raw: String, pasted: String) {
        finish()
        guard Store.loadConfig().learnFromEdits, let app else { return }
        pid = app.processIdentifier
        appName = app.localizedName ?? "app"
        self.raw = raw
        self.pasted = pasted
        started = Date()
        awaySince = nil
        lastReading = nil
        agreed = nil
        misses = 0
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func tick() {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            if awaySince == nil { awaySince = Date() }
            if Date().timeIntervalSince(awaySince!) > 2 { return finish() }
            return
        }
        awaySince = nil
        if Date().timeIntervalSince(started) > 90 { return finish() }
        guard !reading else { return }
        reading = true
        let pid = self.pid, pasted = self.pasted
        Task.detached(priority: .utility) { [weak self] in
            let lines = await ScreenText.windowLines(pid: pid, accurate: true)
            let match = ScreenText.find(pasted, in: lines)
            await MainActor.run {
                guard let self else { return }
                self.reading = false
                guard self.timer != nil else { return }
                guard let match, match.coverage >= 0.4 else {
                    // Gone from the screen (sent, cleared, scrolled away): stop with what we have.
                    self.misses += 1
                    if self.misses >= 2 { self.finish() }
                    return
                }
                self.misses = 0
                if match.text == self.lastReading { self.agreed = match.text }
                self.lastReading = match.text
            }
        }
    }

    private func finish() {
        timer?.invalidate()
        timer = nil
        guard let final = agreed?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        agreed = nil
        let pastedTrim = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        if ScreenText.words(final) != ScreenText.words(pastedTrim) {
            let outcome = Learning.record(app: appName, raw: raw, pasted: pastedTrim, final: final)
            if !outcome.isEmpty { onOutcome(outcome, final) }
        }
    }

    static func focusedField(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func value(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    static func inserted(before: String, now: String) -> String {
        let b = Array(before), n = Array(now)
        var p = 0
        while p < b.count && p < n.count && b[p] == n[p] { p += 1 }
        var s = 0
        while s < b.count - p && s < n.count - p && b[b.count - 1 - s] == n[n.count - 1 - s] { s += 1 }
        guard p <= n.count - s else { return "" }
        return String(n[p..<(n.count - s)])
    }

    /// Electron apps (Slack, etc.) only expose their text boxes after being asked to.
    static func enableAccessibility(pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }
}
