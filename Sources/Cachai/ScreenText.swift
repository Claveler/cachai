import AppKit
import ScreenCaptureKit
import Vision

/// Finds text on screen: screenshots an app's frontmost window and reads it with Apple's on-device
/// text recognition (Vision). Used to locate what Cachai just pasted (for the paste animation) and
/// to see how the user edited it afterwards (for learning). Works the same in every app.
enum ScreenText {
    struct Line {
        let text: String
        /// Screen rectangle, Cocoa coordinates (origin bottom-left of the primary screen).
        let rect: NSRect
    }

    struct Match {
        /// The pasted text as it reads on screen now, trimmed to the span that matches the paste.
        let text: String
        let rect: NSRect
        /// Share of the pasted words found on screen, 0...1.
        let coverage: Double
    }

    /// Reads all text lines in the app's frontmost window.
    static func windowLines(pid: pid_t, accurate: Bool) async -> [Line] {
        await windowSnapshot(pid: pid, accurate: accurate)?.lines ?? []
    }

    struct Snapshot {
        let lines: [Line]
        let image: CGImage
        /// Window bounds in screen points, origin top-left.
        let bounds: CGRect
    }

    /// The window image and the text read from it.
    static func windowSnapshot(pid: pid_t, accurate: Bool) async -> Snapshot? {
        guard let (image, bounds) = await captureWindow(pid: pid) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US", "es-ES"]
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            return nil
        }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let lines: [Line] = (request.results ?? []).compactMap { obs in
            guard let text = obs.topCandidates(1).first?.string else { return nil }
            let b = obs.boundingBox   // normalized, origin bottom-left of the image
            let topLeftY = bounds.minY + (1 - b.maxY) * bounds.height
            let rect = NSRect(x: bounds.minX + b.minX * bounds.width,
                              y: primaryHeight - topLeftY - b.height * bounds.height,
                              width: b.width * bounds.width, height: b.height * bounds.height)
            return Line(text: text, rect: rect)
        }
        return Snapshot(lines: lines, image: image, bounds: bounds)
    }

    /// Where the pasted text is on screen, and how it reads now. Lines that share most of their words
    /// with the paste are grouped (wrapped text spans several lines); the group with the most matching
    /// words wins, and on a tie the lowest one (newest, in terminals and chats).
    static func find(_ pasted: String, in lines: [Line]) -> Match? {
        let pastedWords = Set(words(pasted))
        guard !pastedWords.isEmpty else { return nil }
        let candidates = rows(lines).filter { line in
            let w = words(line.text)
            let hits = w.filter { near($0, in: pastedWords) }.count
            return hits >= min(2, pastedWords.count) && Double(hits) / Double(max(w.count, 1)) >= 0.5
        }
        guard !candidates.isEmpty else { return nil }

        // Group consecutive lines that sit right under each other.
        var groups: [[Line]] = []
        for line in candidates {
            if let last = groups.last?.last, last.rect.minY - line.rect.maxY < last.rect.height * 1.2 {
                groups[groups.count - 1].append(line)
            } else {
                groups.append([line])
            }
        }
        func hits(_ g: [Line]) -> Int {
            let seen = Set(words(g.map(\.text).joined(separator: " ")))
            return pastedWords.filter { near($0, in: seen) }.count
        }
        guard let best = groups.max(by: { (hits($0), -$0.last!.rect.minY) < (hits($1), -$1.last!.rect.minY) })
        else { return nil }
        let rect = best.dropFirst().reduce(best[0].rect) { $0.union($1.rect) }
        let text = trimToPaste(best.map(\.text).joined(separator: " "), pasted: pasted)
        return Match(text: text, rect: rect, coverage: Double(hits(best)) / Double(pastedWords.count))
    }

    /// The text recognizer can return one visual line as several pieces, with tops a pixel or two
    /// apart. Joins the pieces of each row left to right and returns the rows top to bottom, so
    /// wrapped text reads in order ("is dead these days, but" not "is dead but … these days,").
    static func rows(_ lines: [Line]) -> [Line] {
        var rows: [[Line]] = []
        for line in lines.sorted(by: { $0.rect.maxY > $1.rect.maxY }) {
            if let first = rows.last?.first, line.rect.midY > first.rect.minY, line.rect.midY < first.rect.maxY {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        // Pieces of one line sit a word apart; a wide gap means another column (a sidebar,
        // a second pane) that only shares the row, so it stays a line of its own.
        return rows.flatMap { row -> [Line] in
            let ordered = row.sorted { $0.rect.minX < $1.rect.minX }
            var groups: [[Line]] = [[ordered[0]]]
            for line in ordered.dropFirst() {
                let prev = groups[groups.count - 1].last!
                if line.rect.minX - prev.rect.maxX > 2 * max(prev.rect.height, line.rect.height) {
                    groups.append([line])
                } else {
                    groups[groups.count - 1].append(line)
                }
            }
            return groups.map { g in
                Line(text: g.map(\.text).joined(separator: " "),
                     rect: g.dropFirst().reduce(g[0].rect) { $0.union($1.rect) })
            }
        }
    }

    /// Drops words before the first and after the last word that also appears in the paste
    /// (a shell prompt, a chat name, the rest of a line).
    private static func trimToPaste(_ text: String, pasted: String) -> String {
        let pastedWords = Set(words(pasted))
        let tokens = text.split(separator: " ").map(String.init)
        guard let first = tokens.firstIndex(where: { pastedWords.contains(norm($0)) }),
              let last = tokens.lastIndex(where: { pastedWords.contains(norm($0)) }) else { return text }
        return tokens[first...last].joined(separator: " ")
    }

    /// A word matches if it's in the set, or (4+ letters) within a small misread of one that is:
    /// OCR on low-resolution screens turns "main" into "fflain", "permissions" into "pepfflissions".
    static func near(_ word: String, in set: Set<String>) -> Bool {
        if set.contains(word) { return true }
        guard word.count >= 4 else { return false }
        return set.contains { other in
            abs(other.count - word.count) <= 2 && other.count >= 4 && distance(word, other) <= max(1, word.count / 4)
        }
    }

    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }

    static func words(_ s: String) -> [String] {
        s.split(whereSeparator: { $0.isWhitespace }).map { norm(String($0)) }.filter { !$0.isEmpty }
    }

    static func norm(_ s: String) -> String { fold(s.lowercased()).filter { $0.isLetter || $0.isNumber } }

    /// Cyrillic and Greek letters that look like Latin ones: the screen reader sometimes picks
    /// the wrong alphabet ("3x3" read with a Cyrillic х), which is no change at all.
    static func fold(_ s: String) -> String {
        let map: [Character: Character] = [
            "а": "a", "в": "b", "е": "e", "к": "k", "м": "m", "н": "h", "о": "o", "р": "p", "с": "c",
            "т": "t", "у": "y", "х": "x", "і": "i", "ј": "j", "ѕ": "s", "А": "A", "В": "B", "Е": "E",
            "К": "K", "М": "M", "Н": "H", "О": "O", "Р": "P", "С": "C", "Т": "T", "Х": "X", "І": "I",
            "ο": "o", "α": "a", "ν": "v", "Α": "A", "Β": "B", "Ε": "E", "Κ": "K", "Μ": "M", "Ν": "N",
            "Ο": "O", "Ρ": "P", "Τ": "T", "Χ": "X",
        ]
        guard s.contains(where: { map[$0] != nil }) else { return s }
        return String(s.map { map[$0] ?? $0 })
    }

    /// The accurate recognizer takes ~30 s to load the first time; load it at launch on a tiny image.
    static func warmUp() {
        Task.detached(priority: .background) {
            guard let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let image = ctx.makeImage() else { return }
            for level in [VNRequestTextRecognitionLevel.fast, .accurate] {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = level
                request.recognitionLanguages = ["en-US", "es-ES"]
                try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            }
        }
    }

    // MARK: capture

    /// The app's frontmost window as an image, plus its bounds (screen points, origin top-left).
    private static func captureWindow(pid: pid_t) async -> (CGImage, CGRect)? {
        let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                     as? [[String: Any]]) ?? []
        guard let info = infos.first(where: {
                  ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
              }),
              let windowID = info[kCGWindowNumber as String] as? CGWindowID,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict) else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else { return nil }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let cfg = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)   // native: capturing above it breaks recognition
            var w = bounds.width * scale, h = bounds.height * scale
            let longEdge = max(w, h)
            if longEdge > 4000 { w *= 4000 / longEdge; h *= 4000 / longEdge }
            cfg.width = Int(w)
            cfg.height = Int(h)
            cfg.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            return (image, bounds)
        } catch {
            return nil
        }
    }
}
