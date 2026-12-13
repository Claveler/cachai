import SwiftUI

/// One word in the bar. The id decides the animation: a word that keeps its id stays (and slides
/// if it moves); a new id blurs in. That is how live words appear softly and how the cleanup's
/// changes show up: unchanged words keep their id, changed ones get a new one and are highlighted.
struct Word: Identifiable, Equatable {
    let id: String
    let text: String
    var changed = false
}

enum Words {
    /// Live or raw text: ids by position, so only new words animate in.
    static func plain(_ text: String, prefix: String, maxChars: Int = 140) -> [Word] {
        trimmed(tokens(text).enumerated().map { Word(id: "\(prefix)\($0.offset)", text: $0.element) }, maxChars)
    }

    /// The pasted text against what Whisper heard: words matched to the transcript keep its ids,
    /// the rest are marked changed. Matching ignores case and punctuation.
    static func diff(raw: String, final: String, maxChars: Int = 220) -> [Word] {
        let a = tokens(raw), b = tokens(final)
        let na = a.map(norm), nb = b.map(norm)
        var lcs = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        if !a.isEmpty && !b.isEmpty {
            for i in stride(from: a.count - 1, through: 0, by: -1) {
                for j in stride(from: b.count - 1, through: 0, by: -1) {
                    lcs[i][j] = na[i] == nb[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
                }
            }
        }
        var out: [Word] = []
        var i = 0, j = 0
        while j < b.count {
            if i < a.count && na[i] == nb[j] {
                // Same word; keep the raw id unless only its punctuation/case changed visibly.
                out.append(Word(id: "r\(i)", text: b[j], changed: false))
                i += 1; j += 1
            } else if i < a.count && lcs[i + 1][j] >= lcs[i][j + 1] {
                i += 1
            } else {
                out.append(Word(id: "f\(j)", text: b[j], changed: !nb[j].isEmpty))
                j += 1
            }
        }
        return trimmed(out, maxChars)
    }

    private static func tokens(_ s: String) -> [String] {
        s.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    private static func norm(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Keep the end of long text (the newest words), led by an ellipsis.
    private static func trimmed(_ words: [Word], _ maxChars: Int) -> [Word] {
        var total = 0, start = words.count
        while start > 0 && total + words[start - 1].text.count + 1 <= maxChars {
            total += words[start - 1].text.count + 1
            start -= 1
        }
        guard start > 0 else { return words }
        return [Word(id: "ellipsis", text: "…")] + words[start...]
    }
}

/// Lays words out left to right, wrapping like text.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                y += lineHeight + lineSpacing
                x = 0
                lineHeight = 0
            }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: proposal.width ?? widest, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                y += lineHeight + lineSpacing
                x = bounds.minX
                lineHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

/// Blur + fade, for words arriving.
struct BlurFade: ViewModifier {
    let radius: CGFloat
    let opacity: Double
    func body(content: Content) -> some View { content.blur(radius: radius).opacity(opacity) }
}

extension AnyTransition {
    static var wordIn: AnyTransition {
        .asymmetric(insertion: .modifier(active: BlurFade(radius: 6, opacity: 0), identity: BlurFade(radius: 0, opacity: 1)),
                    removal: .opacity)
    }
}

struct WordsView: View {
    let words: [Word]
    let dimmed: Bool
    let highlight: Bool
    private let accent = Color(red: 0.92, green: 0.30, blue: 0.24)

    var body: some View {
        FlowLayout(spacing: 4) {
            ForEach(words) { word in
                Text(word.text)
                    .font(.system(size: 14))
                    .foregroundStyle(word.changed && highlight ? AnyShapeStyle(accent)
                                     : dimmed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .fontWeight(word.changed && highlight ? .semibold : .regular)
                    .transition(.wordIn)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: words)
        .animation(.easeOut(duration: 0.6), value: highlight)
    }
}

/// A checkmark in a circle that draws itself in.
struct DrawnCheck: View {
    let progress: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(Color.green.opacity(0.9))
            CheckShape()
                .trim(from: 0, to: progress)
                .stroke(.white, style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
                .padding(5)
        }
        .frame(width: 22, height: 22)
    }
}

struct CheckShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + rect.width * 0.12, y: rect.midY + rect.height * 0.02))
        p.addLine(to: CGPoint(x: rect.minX + rect.width * 0.4, y: rect.maxY - rect.height * 0.16))
        p.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.08, y: rect.minY + rect.height * 0.2))
        return p
    }
}
