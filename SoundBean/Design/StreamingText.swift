import SwiftUI
import QuartzCore

private struct WordArrival: TextAttribute {
    let time: TimeInterval
}

private struct WordRenderer: TextRenderer {
    let now: TimeInterval
    let duration: TimeInterval

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                guard let arrival = run[WordArrival.self] else {
                    context.draw(run)
                    continue
                }
                let age = now - arrival.time
                let t = min(1, max(0, age / duration))
                let smooth = t * t * (3 - 2 * t)
                var layer = context
                layer.opacity *= smooth
                layer.draw(run)
            }
        }
    }
}

/// Tracks character-offset arrival timestamps across streaming transcript updates so CJK
/// re-segmentation or volatile suffix replacements never re-fade already-revealed characters.
@MainActor
final class StreamRevealTracker {
    struct Span: Sendable {
        let utf8Start: Int
        let utf8End: Int
        let arrival: TimeInterval
    }

    static let fadeDuration: TimeInterval = 0.30
    static let maxStagger: TimeInterval = 0.016
    static let maxHorizon: TimeInterval = 0.096

    private(set) var previousText: String = ""
    private var charArrivals: [TimeInterval] = []

    func reset() {
        previousText = ""
        charArrivals.removeAll()
    }

    func update(to newText: String, now: TimeInterval = CACurrentMediaTime(), animate: Bool = true) -> [Span] {
        guard animate, !newText.isEmpty else {
            previousText = newText
            charArrivals = Array(repeating: -10, count: newText.utf8.count)
            return []
        }

        let oldUTF8 = Array(previousText.utf8)
        let newUTF8 = Array(newText.utf8)
        var common = 0
        let minLen = min(oldUTF8.count, newUTF8.count)
        while common < minLen && oldUTF8[common] == newUTF8[common] {
            common += 1
        }
        // Align back to UTF-8 scalar start boundary
        while common > 0 && (newUTF8[common] & 0b1100_0000) == 0b1000_0000 {
            common -= 1
        }

        var updatedArrivals = Array(repeating: now, count: newUTF8.count)
        if common > 0 && common <= charArrivals.count {
            updatedArrivals.replaceSubrange(0..<common, with: charArrivals[0..<common])
        }

        // Stagger newly appended words within a bounded 96ms horizon
        if common < newUTF8.count,
           let tailStart = String.Index(utf8Offset: common, in: newText) {
            var nextTime = max(now, (charArrivals.prefix(common).max() ?? now) + Self.maxStagger)
            nextTime = min(nextTime, now + Self.maxHorizon)
            let tail = newText[tailStart...]
            tail.enumerateSubstrings(in: tail.startIndex..<tail.endIndex, options: .byWords) { _, wordRange, enclosingRange, _ in
                let r = enclosingRange.lowerBound..<max(wordRange.upperBound, enclosingRange.upperBound)
                let s = r.lowerBound.utf8Offset(in: newText)
                let e = r.upperBound.utf8Offset(in: newText)
                if s >= common && e <= updatedArrivals.count && s < e {
                    for idx in s..<e {
                        updatedArrivals[idx] = nextTime
                    }
                    nextTime = min(now + Self.maxHorizon, nextTime + Self.maxStagger)
                }
            }
        }

        previousText = newText
        charArrivals = updatedArrivals

        // Coalesce active fading spans
        var spans: [Span] = []
        var i = 0
        while i < updatedArrivals.count {
            let t = updatedArrivals[i]
            if t + Self.fadeDuration <= now {
                i += 1
                continue
            }
            var j = i + 1
            while j < updatedArrivals.count && abs(updatedArrivals[j] - t) < 0.004 {
                j += 1
            }
            spans.append(Span(utf8Start: i, utf8End: j, arrival: t))
            i = j
        }
        return spans
    }
}

private extension String.Index {
    init?(utf8Offset: Int, in string: String) {
        let utf8 = string.utf8
        guard utf8Offset >= 0 && utf8Offset <= utf8.count else { return nil }
        let idx = utf8.index(utf8.startIndex, offsetBy: utf8Offset)
        self = idx
    }

    func utf8Offset(in string: String) -> Int {
        string.utf8.distance(from: string.utf8.startIndex, to: self.samePosition(in: string.utf8) ?? string.utf8.endIndex)
    }
}

/// Renders live streaming transcription text with MausBot's 60fps `TextRenderer` word fade,
/// automatically reverting to a plain static `Text` once the last word settles.
struct StreamingTranscriptText: View {
    let text: String
    let isStreaming: Bool

    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var tracker = StreamRevealTracker()
    @State private var spans: [StreamRevealTracker.Span] = []

    var body: some View {
        let now = CACurrentMediaTime()
        let deadline = (spans.map(\.arrival).max() ?? -.infinity) + StreamRevealTracker.fadeDuration
        Group {
            if isStreaming && !reduced && !spans.isEmpty && now < deadline {
                let composedText = buildMarkedText(now: now)
                let origin = Date.now
                let ticks = max(1, Int(ceil((deadline - now) * 60)))
                let dates = (0...ticks).map { origin.addingTimeInterval(Double($0) / 60) }
                TimelineView(.explicit(dates)) { _ in
                    let current = CACurrentMediaTime()
                    if current >= deadline {
                        Text(verbatim: text)
                    } else {
                        composedText.textRenderer(WordRenderer(now: current, duration: StreamRevealTracker.fadeDuration))
                    }
                }
            } else {
                Text(verbatim: text)
            }
        }
        .onChange(of: text, initial: true) { _, newValue in
            spans = tracker.update(to: newValue, animate: isStreaming && !reduced)
        }
        .onChange(of: isStreaming) { _, active in
            if !active { spans = [] }
        }
    }

    private func buildMarkedText(now: TimeInterval) -> Text {
        var pieces: [Text] = []
        var cursor = 0
        let total = text.utf8.count

        func slice(_ from: Int, _ to: Int) -> String {
            guard from < to,
                  let s = String.Index(utf8Offset: from, in: text),
                  let e = String.Index(utf8Offset: to, in: text) else { return "" }
            return String(text[s..<e])
        }

        for span in spans where span.arrival + StreamRevealTracker.fadeDuration > now {
            let start = max(cursor, min(total, span.utf8Start))
            let end = max(start, min(total, span.utf8End))
            if start > cursor {
                pieces.append(Text(verbatim: slice(cursor, start)))
            }
            if end > start {
                pieces.append(
                    Text(verbatim: slice(start, end))
                        .customAttribute(WordArrival(time: span.arrival))
                )
                cursor = end
            }
        }
        if cursor < total {
            pieces.append(Text(verbatim: slice(cursor, total)))
        }
        return mergePieces(pieces[...])
    }

    private func mergePieces(_ slice: ArraySlice<Text>) -> Text {
        guard slice.count > 1 else { return slice.first ?? Text(verbatim: "") }
        let mid = slice.startIndex + slice.count / 2
        return Text("\(mergePieces(slice[..<mid]))\(mergePieces(slice[mid...]))")
    }
}
