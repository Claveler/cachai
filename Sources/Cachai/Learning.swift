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

    /// What the edit watcher saw, in Application Support/Cachai/learn.log (last ~300 lines), to see
    /// why an edit in some app taught nothing.
    static func log(_ m: String) {
        let url = Store.dir.appendingPathComponent("learn.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        lines.append("[\(stamp)] \(m)")
        try? lines.suffix(300).joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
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
        guard let found = fixes(pasted: pasted, final: final) else { return outcome }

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
        for (wrong, right) in found {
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

    /// The fixes one edit teaches, word or phrase on either side (up to 6 words each), or nil when
    /// the edit is a rewrite rather than a fix. Changes a word or two apart count as one phrase,
    /// a word added or removed is kept with its neighbour ("en la" → "en la historia"), and changes
    /// that look like a misreading of the screen rather than the user's edit are skipped.
    static func fixes(pasted: String, final: String) -> [(String, String)]? {
        let a = tokens(pasted), b = tokens(final)
        guard !a.isEmpty, !b.isEmpty, normJoin(a) != normJoin(b) else { return nil }
        // Several non-words that weren't in the paste: a garbled reading, not the user typing.
        if garbled(added: Set(b.map(norm)).subtracting(a.map(norm))) { return nil }
        var spans = mergeNearby(dropMoves(replaceSpans(a, b), a, b))
        let changed = spans.reduce(0) { $0 + max($1.a.count, $1.b.count) }
        // A fix, not a rewrite: at most half of the words, and at most 12 of them.
        guard changed > 0, changed <= 12, Double(changed) <= Double(a.count) / 2 + 1 else { return nil }

        // A reading cut short at either end (the window clipped the line, or the user was mid-retype)
        // isn't an edit: drop changes touching a cut-off start or end.
        let cutStart = startsLower(b) && !startsLower(a)
        // Only the first letter's case changed at the start: a cut-off reading, or a sentence
        // capital, either way not a fix.
        spans.removeAll { $0.a.lowerBound == 0 && $0.a.count == 1 && $0.b.count == 1 && a[0].lowercased() == b[0].lowercased() }
        let cutEnd = endsSentence(a) && !endsSentence(b)
        spans.removeAll { ($0.a.lowerBound == 0 && cutStart) || ($0.a.upperBound == a.count && cutEnd) }

        var out: [(String, String)] = []
        for var s in spans {
            // Three or more words added in one place without replacing any: the user wrote more
            // (or the reading caught nearby text), not a misheard word put right.
            if s.a.isEmpty && s.b.count >= 3 { continue }
            // Three or more words gone without a replacement: a line the reading lost, or a cut.
            if s.b.isEmpty && s.a.count >= 3 { continue }
            // A word that starts with an apostrophe is the tail of one the reading cut ("'s" of "It's").
            if b[s.b].contains(where: { $0.hasPrefix("'") || $0.hasPrefix("\u{2019}") }) { continue }
            // A lone "#", "@" or "›" is screen furniture (a channel name, a breadcrumb), not typing.
            if b[s.b].contains(where: { ["#", "@", "›", "»", "•", "|", "·"].contains($0) }) { continue }
            // Only added or only removed words: keep a neighbouring word so the fix has an anchor.
            if s.a.isEmpty || s.b.isEmpty {
                if s.a.lowerBound > 0 && s.b.lowerBound > 0 {
                    s.a = (s.a.lowerBound - 1)..<s.a.upperBound; s.b = (s.b.lowerBound - 1)..<s.b.upperBound
                } else if s.a.upperBound < a.count && s.b.upperBound < b.count {
                    s.a = s.a.lowerBound..<(s.a.upperBound + 1); s.b = s.b.lowerBound..<(s.b.upperBound + 1)
                } else { continue }
            }
            guard (1...6).contains(s.a.count), (1...6).contains(s.b.count) else { continue }
            let wrong = phrase(a[s.a]), right = repairMisreads(phrase(a[s.a]), phrase(b[s.b]))
            // A fix lives inside one sentence; across a sentence end it's rewriting, or a lost line.
            let crossesSentence = { (p: String) in p.range(of: #"[.!?]\s+\S"#, options: .regularExpression) != nil }
            guard !wrong.isEmpty, !right.isEmpty, wrong != right,
                  !crossesSentence(wrong), !crossesSentence(right),
                  !looksMisread(wrong, right) else { continue }
            out.append((wrong, right))
        }
        return out.isEmpty ? nil : out
    }

    /// Words that only moved aren't a fix: the screen reader put a wrapped line's pieces in another
    /// order. A change whose removed words are all added back by other changes (or whose added words
    /// were all removed elsewhere) is one end of a move, and is dropped.
    static func dropMoves(_ spans: [Span], _ a: [String], _ b: [String]) -> [Span] {
        func bag(_ w: ArraySlice<String>) -> [String: Int] {
            w.map(norm).filter { !$0.isEmpty }.reduce(into: [:]) { $0[$1, default: 0] += 1 }
        }
        func minus(_ x: [String: Int], _ y: [String: Int]) -> [String: Int] {
            x.reduce(into: [:]) { r, e in let n = e.value - (y[e.key] ?? 0); if n > 0 { r[e.key] = n } }
        }
        func covered(_ x: [String: Int], by y: [String: Int]) -> Bool {
            !x.isEmpty && x.allSatisfy { (y[$0.key] ?? 0) >= $0.value }
        }
        let removed = spans.map { minus(bag(a[$0.a]), bag(b[$0.b])) }
        let added = spans.map { minus(bag(b[$0.b]), bag(a[$0.a])) }
        func others(_ all: [[String: Int]], but k: Int) -> [String: Int] {
            all.indices.filter { $0 != k }.reduce(into: [:]) { r, i in all[i].forEach { r[$0.key, default: 0] += $0.value } }
        }
        return spans.indices.filter { k in
            // Same words, another order: a reorder, not a fix.
            !(removed[k].isEmpty && added[k].isEmpty && !spans[k].a.isEmpty) &&
            !covered(removed[k], by: others(added, but: k)) && !covered(added[k], by: others(removed, but: k))
        }.map { spans[$0] }
    }

    /// Two or more new words that aren't real words (and aren't glossary terms).
    static func garbled(added: Set<String>) -> Bool {
        let g = Glossary.load()
        let terms = Set((g.both + g.english + g.spanish).map { $0.lowercased() })
        let odd = added.filter { $0.count >= 2 && !terms.contains($0.lowercased()) && hasMisspelling($0) }
        return odd.count >= 2
    }

    /// Words joined, with the punctuation at the phrase's two ends stripped (inside kept).
    private static func phrase(_ words: ArraySlice<String>) -> String {
        let joined = words.joined(separator: " ")
        var p = joined.trimmingCharacters(in: .punctuationCharacters.union(.symbols).union(.whitespaces))
        // An abbreviation keeps its last dot: "B.C." stays "B.C.", not "B.C".
        if p.contains("."), let last = words.last, let lastWord = last.split(separator: ".").last,
           lastWord.count <= 2, joined.hasPrefix(p), joined.dropFirst(p.count).hasPrefix(".") { p += "." }
        return p
    }

    /// Same words, case included (punctuation and spacing ignored).
    static func sameWords(_ x: String, _ y: String) -> Bool { normJoin(tokens(x)) == normJoin(tokens(y)) }

    private static func startsLower(_ t: [String]) -> Bool { t.first?.first?.isLowercase ?? false }
    private static func endsSentence(_ t: [String]) -> Bool {
        guard let c = t.last?.last else { return false }
        return ".!?".contains(c)
    }

    /// Inside a phrase the user did fix, the screen reader can still misread a letter of another
    /// word ("Stuart MacDonald" → "Stewart Macbonald"). A word of the new phrase that isn't a real
    /// word, one or two letters from a real word of the old phrase, is put back to that word, so the
    /// rule keeps only what the user changed.
    static func repairMisreads(_ wrong: String, _ right: String) -> String {
        let old = tokens(wrong)
        let lower = { (t: String) in norm(t).lowercased() }
        let g = Glossary.load()
        let terms = Set((g.both + g.english + g.spanish).map { $0.lowercased() })
        return tokens(right).map { t in
            let w = lower(t)
            guard w.count >= 4, !old.contains(where: { lower($0) == w }), !terms.contains(w),
                  hasMisspelling(norm(t)),
                  let real = old.first(where: { o in
                      (1...2).contains(ScreenText.distance(lower(o), w)) && !hasMisspelling(norm(o))
                  })
            else { return t }
            return real
        }.joined(separator: " ")
    }

    /// A real word turned into a non-word one or two letters away ("glass" → "qlass") is the screen
    /// reader misreading a letter, not the user fixing a word.
    /// Likewise a space lost or added ("I make" → "Imake"), unless the result is a glossary term.
    static func looksMisread(_ wrong: String, _ right: String) -> Bool {
        // Characters the screen reader mixes up: 0/O, 1/l/I, 5/S, rn/m.
        let fold = { (s: String) in
            s.lowercased().replacingOccurrences(of: "rn", with: "m")
                .map { c -> Character in ["0": "o", "1": "l", "i": "l", "5": "s"][c] ?? c }
        }
        if wrong.lowercased() != right.lowercased(), String(fold(wrong)) == String(fold(right)) { return true }
        // A lowercase word turned capitalized and one letter off ("for" → "Tor"): a misread letter.
        if wrong.first?.isLowercase == true, right.first?.isUppercase == true, !wrong.contains(" "),
           ScreenText.distance(wrong.lowercased(), right.lowercased()) == 1 { return true }
        guard !hasMisspelling(wrong), hasMisspelling(right) else { return false }
        let squash = { (s: String) in s.filter { !$0.isWhitespace } }
        if squash(wrong) == squash(right) {
            let g = Glossary.load()
            return !(g.both + g.english + g.spanish).contains { $0.caseInsensitiveCompare(right) == .orderedSame }
        }
        return ScreenText.distance(wrong.lowercased(), right.lowercased()) <= 2
    }

    // MARK: word diff

    private static func tokens(_ s: String) -> [String] { s.split(whereSeparator: { $0.isWhitespace }).map(String.init) }
    /// Letters and digits, case kept: "box office" → "Box Office" is a fix worth learning.
    private static func norm(_ s: String) -> String { ScreenText.fold(s).filter { $0.isLetter || $0.isNumber } }
    private static func normJoin(_ t: [String]) -> String { t.map(norm).joined(separator: " ") }

    struct Span { var a: Range<Int>; var b: Range<Int> }

    /// Replaced spans between two word lists (deletions and insertions paired up between matches),
    /// as index ranges into each list.
    static func replaceSpans(_ a: [String], _ b: [String]) -> [Span] {
        let na = a.map(norm), nb = b.map(norm)
        var lcs = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                lcs[i][j] = na[i] == nb[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        var spans: [Span] = []
        var i = 0, j = 0, si = 0, sj = 0
        func flush() {
            if si < i || sj < j { spans.append(Span(a: si..<i, b: sj..<j)) }
        }
        while i < a.count || j < b.count {
            if i < a.count && j < b.count && na[i] == nb[j] {
                flush(); i += 1; j += 1; si = i; sj = j
            } else if j < b.count && (i == a.count || lcs[i][j + 1] >= lcs[i + 1][j]) {
                j += 1
            } else {
                i += 1
            }
        }
        flush()
        return spans
    }

    /// Changes with one unchanged word between them are one phrase edit: "Puedes hacer los" →
    /// "Vas a hacer tus" splits at "hacer" but is one fix.
    static func mergeNearby(_ spans: [Span]) -> [Span] {
        var out: [Span] = []
        for s in spans {
            if let last = out.last, s.a.lowerBound - last.a.upperBound <= 1, s.b.lowerBound - last.b.upperBound <= 1,
               s.a.upperBound - last.a.lowerBound <= 6, s.b.upperBound - last.b.lowerBound <= 6 {
                out[out.count - 1] = Span(a: last.a.lowerBound..<s.a.upperBound, b: last.b.lowerBound..<s.b.upperBound)
            } else {
                out.append(s)
            }
        }
        return out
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

    /// One watch, from the paste until Cachai decides. Every screen read and key press checks that
    /// its watch is still the current one, so nothing from an earlier dictation reaches a later one.
    private final class Watch {
        let pid: pid_t
        let appName: String
        let raw: String
        let pasted: String
        let started = Date()
        var timer: Timer?
        var keyMonitor: Any?
        var phase = Phase.watching(Readings())

        enum Phase {
            /// Reading the window every 1.5 s.
            case watching(Readings)
            /// Return was pressed: one last read, then decide.
            case sending(agreed: String?)
        }
        struct Readings {
            /// The previous read, and the last one two reads in a row agreed on.
            var last: String?
            var agreed: String?
            /// Reads in a row that didn't find the text (2 = it's gone).
            var misses = 0
            /// Agreeing reads in a row that differ from the paste (3 = the edit is done, about 4.5 s).
            var settled = 0
            /// When the user left the app (back within 2 s doesn't count).
            var awaySince: Date?
            /// A read is in flight.
            var reading = false
        }

        init(pid: pid_t, appName: String, raw: String, pasted: String) {
            self.pid = pid; self.appName = appName; self.raw = raw; self.pasted = pasted
        }

        var agreed: String? {
            switch phase {
            case .watching(let r): r.agreed
            case .sending(let agreed): agreed
            }
        }

        func stop() {
            timer?.invalidate()
            timer = nil
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
    }
    private var current: Watch?

    func watch(app: NSRunningApplication?, before: String, raw: String, pasted: String) {
        if let current { finish(current, "a new dictation") }
        guard Store.loadConfig().learnFromEdits, let app else { return }
        let w = Watch(pid: app.processIdentifier, appName: app.localizedName ?? "app", raw: raw, pasted: pasted)
        current = w
        Learning.log("\(w.appName): watching \"\(pasted.prefix(60))\"")
        // Return (or ⌘Return) in that app sends the message: decide right away. ⇧Return is a new line.
        // Only key codes are looked at, only while this watch lasts, and nothing is recorded.
        w.keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self, weak w] event in
            guard let self, let w, event.keyCode == 36 || event.keyCode == 76,
                  !event.modifierFlags.contains(.shift),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == w.pid else { return }
            self.sent(w)
        }
        w.timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self, weak w] _ in
            guard let self, let w else { return }
            self.tick(w)
        }
    }

    private func tick(_ w: Watch) {
        guard current === w, case .watching(var r) = w.phase else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != w.pid {
            let since = r.awaySince ?? Date()
            r.awaySince = since
            w.phase = .watching(r)
            if Date().timeIntervalSince(since) > 2 { finish(w, "left the app") }
            return
        }
        r.awaySince = nil
        if Date().timeIntervalSince(w.started) > 90 { w.phase = .watching(r); return finish(w, "90 s up") }
        guard !r.reading else { w.phase = .watching(r); return }
        r.reading = true
        w.phase = .watching(r)
        let pid = w.pid, pasted = w.pasted
        Task.detached(priority: .utility) { [weak self] in
            let lines = await ScreenText.windowLines(pid: pid, accurate: true)
            let match = ScreenText.find(pasted, in: lines)
            await MainActor.run { self?.read(match, lines: lines.count, for: w) }
        }
    }

    private func read(_ match: ScreenText.Match?, lines: Int, for w: Watch) {
        guard current === w, case .watching(var r) = w.phase else { return }
        r.reading = false
        defer { if current === w, case .watching = w.phase { w.phase = .watching(r) } }
        guard let match, match.coverage >= 0.4 else {
            // Gone from the screen (sent, cleared, scrolled away): stop with what we have.
            r.misses += 1
            Learning.log("\(w.appName): not found (best \(String(format: "%.2f", match?.coverage ?? 0)), \(lines) lines)")
            if r.misses >= 2 { w.phase = .watching(r); finish(w, "text gone") }
            return
        }
        r.misses = 0
        Learning.log("\(w.appName): read \(String(format: "%.2f", match.coverage)) \"\(match.text.prefix(80))\"")
        if match.text == r.last {
            r.agreed = match.text
            // Edited and left alone for a few seconds: decide now, while the user is still here,
            // instead of when they leave the app (a terminal keeps the text on screen).
            r.settled = Learning.sameWords(match.text, w.pasted) ? 0 : r.settled + 1
        } else {
            r.settled = 0
        }
        r.last = match.text
        if r.settled >= 3 { w.phase = .watching(r); finish(w, "edit settled") }
    }

    /// Test hook (CACHAI_WATCH_TEST with CACHAI_WATCH_SEND=seconds): as if Return were pressed now.
    func simulateSend() { if let current { sent(current) } }

    /// The user pressed Return: read the text once more (it may have moved, into the chat or the
    /// terminal's history, but it is still on screen), take that as the final version and decide.
    private func sent(_ w: Watch) {
        guard current === w, case .watching = w.phase else { return }
        w.phase = .sending(agreed: w.agreed)
        w.stop()
        Learning.log("\(w.appName): sent")
        let pid = w.pid, pasted = w.pasted
        Task.detached(priority: .userInitiated) { [weak self] in
            // Two readings that agree, like while watching: one read can catch the screen mid-redraw
            // ("better fretboard" read as "oetter tretooard").
            var reads: [String] = []
            for wait in [400, 500] {
                try? await Task.sleep(for: .milliseconds(wait))
                let match = ScreenText.find(pasted, in: await ScreenText.windowLines(pid: pid, accurate: true))
                if let match, match.coverage >= 0.4 {
                    reads.append(match.text)
                    Learning.log("\(w.appName): read after send \(String(format: "%.2f", match.coverage)) \"\(match.text.prefix(80))\"")
                }
            }
            await MainActor.run {
                guard let self, self.current === w else { return }
                if reads.count == 2, Learning.sameWords(reads[0], reads[1]) {
                    w.phase = .sending(agreed: reads[1])
                } else if !reads.isEmpty {
                    Learning.log("\(w.appName): readings after send disagree, keeping the one before")
                }
                self.finish(w, "after send")
            }
        }
    }

    /// Ends the watch and learns from the last agreed reading, if the user changed the text.
    private func finish(_ w: Watch, _ why: String) {
        guard current === w else { return }
        current = nil
        w.stop()
        Learning.log("\(w.appName): done (\(why))")
        guard let final = w.agreed?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            Learning.log("\(w.appName): no steady reading")
            return
        }
        let pasted = w.pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        if Learning.sameWords(final, pasted) {
            Learning.log("\(w.appName): no edit")
        } else {
            let outcome = Learning.record(app: w.appName, raw: w.raw, pasted: pasted, final: final)
            Learning.log("\(w.appName): edit \"\(final.prefix(80))\" → " + (outcome.isEmpty ? "nothing to learn" :
                (outcome.noticed + outcome.learned).map { "\($0.wrong) → \($0.right)" }.joined(separator: "; ")))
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
