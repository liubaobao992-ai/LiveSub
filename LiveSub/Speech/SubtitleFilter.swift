import Foundation

/// One visible hypothesis, one pending revision. After expiry only comparison
/// fingerprints survive, so a recognizer can still extend the previous segment.
struct SubtitleFilter {
    private let language: SourceLanguage
    init(language: SourceLanguage = .english) { self.language = language }

    struct Line: Equatable {
        let text: String
        let start: Double
        let end: Double
        var confidence: Double? = nil
        var isFinal = false
        var id = UUID()
        var key: String {
            text.lowercased().trimmingCharacters(in: .punctuationCharacters)
        }
    }

    private struct Unit {
        let start: String.Index
        let key: String
        var closed = false
        var separated = false
    }

    private struct Signature: Equatable {
        let count: Int
        let fingerprint: Int

        init(_ units: ArraySlice<Unit>) {
            count = units.count
            var hasher = Hasher()
            for unit in units { hasher.combine(unit.key) }
            fingerprint = hasher.finalize()
        }

        func matchesPrefix(of units: [Unit]) -> Bool {
            count <= units.count && self == Signature(units.prefix(count))
        }
    }

    private struct Span {
        let start: Double
        var end: Double
        var final: Bool
        let full: Signature
        let visible: Signature
        let consumed: Signature?
        // A recognizer can drop the oldest sentences before its next
        // revision. Retain bounded fingerprints, never the old text.
        let rolling: (prefix: Signature, full: Signature)?

        func matches(_ signature: Signature) -> Bool {
            signature == full || signature == visible || signature == rolling?.full
        }
    }

    private(set) var shown: Line?
    // A matching final can improve language arbitration without invalidating
    // a translation that is already in flight for the identical shown line.
    private(set) var confirmed: Line?
    private var prior: Span?
    private var pending: (line: Line, span: Span)?
    private var burst: (since: Double, end: Double)?
    private var shownAt = -Double.infinity
    private var due = Double.infinity
    private var latestEnd = -Double.infinity
    private var finalizedThrough = -Double.infinity

    private var spaced: Bool { language == .english || language == .russian }
    private static let sentenceMarks = ".?!。？！…"
    private static let separators = ".?!,;:。？！、，；：…"
    private static let englishDangling: Set<String> = [
        "a", "an", "the", "my", "our", "your", "their", "of", "to", "and", "or", "for", "by",
        "in", "at", "on", "with", "can", "could", "should", "would", "will", "let's",
        "is", "am", "are", "was", "were", "be", "does", "did", "do"
    ]
    private static let russianDangling: Set<String> = [
        "в", "во", "к", "ко", "с", "со", "о", "об", "от", "из", "у", "для", "на", "по",
        "за", "до", "под", "над", "перед", "через", "при", "и", "но", "а", "или", "не", "ни", "чтобы"
    ]

    mutating func expire() {
        shown = nil
        confirmed = nil
        pending = nil
        burst = nil
        due = .infinity
    }

    // Keep source indices for display. Compare words (including internal
    // apostrophes and decimals) or individual Japanese/Korean graphemes.
    private func units(in text: String) -> [Unit] {
        var result: [Unit] = []
        func mark(_ c: Character) {
            guard !result.isEmpty, Self.separators.contains(c) else { return }
            result[result.count - 1].separated = true
            if Self.sentenceMarks.contains(c) { result[result.count - 1].closed = true }
        }
        if spaced {
            for word in text.split(separator: " ") {
                guard let first = word.firstIndex(where: { $0.isLetter || $0.isNumber }),
                      let last = word.lastIndex(where: { $0.isLetter || $0.isNumber }) else {
                    for c in word { mark(c) }
                    continue
                }
                result.append(Unit(start: word.startIndex, key: word[first...last].lowercased()))
                for c in word[word.index(after: last)...] { mark(c) }
            }
        } else {
            for index in text.indices {
                let c = text[index]
                if c.isLetter || c.isNumber {
                    result.append(Unit(start: index, key: c.lowercased()))
                } else { mark(c) }
            }
        }
        return result
    }

    /// A cumulative revision may start with the old sentence, its last few
    /// words, or no prefix at all. Verify any cut again on *every* revision.
    private func prefixLength(_ units: [Unit], prior: Span, start: Double, end: Double, now: Double) -> Int {
        // CaptionDelivery can clear the overlay while a music bed keeps
        // analysis running. Use the visual timeout only when deciding where
        // to trim a verified overlapping prefix. Do not expire pending work.
        let expired = shown == nil || now - shownAt > 4.5
        let paused = expired || end - prior.end > 2.5
        for case let stamp? in [prior.full, prior.rolling?.full, prior.visible] where stamp.matchesPrefix(of: units) {
            let boundary = units[stamp.count - 1]
            if boundary.closed || (paused && boundary.separated) || (expired && stamp.count >= 2) {
                return stamp.count
            }
        }
        if let consumed = prior.consumed, consumed.matchesPrefix(of: units) { return consumed.count }
        // "A. B. C." may also roll into "B. corrected C." Remove just
        // the old sentence, and keep all corrections to the current one.
        // Never strip a standalone answer that matches the older sentence.
        if start > prior.start + 0.08, let old = prior.rolling?.prefix,
           old.count < units.count, old.matchesPrefix(of: units), units[old.count - 1].closed {
            return old.count
        }
        guard let shown, start > prior.start + 0.08 else { return 0 }
        let previous = self.units(in: shown.text)
        let minimum = spaced ? 2 : 4
        for n in stride(from: min(previous.count, units.count), through: minimum, by: -1) {
            // A shifted final sometimes contains only the tail of the
            // punctuated partial, now with the punctuation removed.
            let alignedTail = n == units.count && previous.last?.closed == true && abs(end - prior.end) <= 0.15
            guard prior.final || units[n - 1].closed || alignedTail else { continue }
            if previous.suffix(n).elementsEqual(units.prefix(n), by: { $0.key == $1.key }) { return n }
        }
        return 0
    }

    mutating func submit(_ text: String, start: Double, end: Double, final: Bool,
                         confidence: Double? = nil, now: Double) -> Line? {
        confirmed = nil
        guard now.isFinite, start.isFinite, end.isFinite, end >= start,
              end > finalizedThrough, end >= latestEnd - (final ? 0.15 : 0) else { return nil }
        let text = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !text.isEmpty else { return nil }
        let units = units(in: text)
        // A standalone punctuation event must not advance the speech clock.
        guard let last = units.last else { return nil }
        let full = Signature(units[...])
        // Final alignment can move earlier. Near-identical end times
        // may also complete an unfinished prefix, including a final number.
        var completesPrefix = false
        if end < latestEnd {
            guard let lastSpan = pending?.span ?? prior, lastSpan.end == latestEnd else { return nil }
            completesPrefix = !lastSpan.final && end >= latestEnd - 0.04 && end > lastSpan.start &&
                lastSpan.full.count >= 2 && units.count > lastSpan.full.count &&
                lastSpan.full.matchesPrefix(of: units)
            guard lastSpan.matches(full) || completesPrefix else { return nil }
        }
        if !final, let previous = pending?.line ?? shown, let previousSpan = pending?.span ?? prior,
           start <= previous.start + 0.08, end <= previous.end + 0.15, units.count < previousSpan.visible.count {
            // Out-of-order partials can share the same end timestamp.
            if full.matchesPrefix(of: self.units(in: previous.text)) { return nil }
        }
        latestEnd = max(latestEnd, end)
        if final { finalizedThrough = latestEnd }
        var skip = 0
        if let prior, start < prior.end,
           start <= prior.start + 0.08 || prior.end - start >= min(0.15, (end - start) * 0.5) {
            if prior.matches(full) {
                pending = nil
                if !prior.final {
                    self.prior?.end = latestEnd
                    if final {
                        confirmed = shown
                        self.prior?.final = true
                    }
                }
                return nil
            }
            if completesPrefix && prior.full.matchesPrefix(of: units) {
                // Replace the provisional sentence, keeping any older
                // sentences hidden even if the partial ended in a period.
                if let consumed = prior.consumed, consumed.matchesPrefix(of: units) { skip = consumed.count }
            } else {
                skip = prefixLength(units, prior: prior, start: start, end: end, now: now)
            }
            guard skip < units.count else { pending = nil; return nil }
        }

        // Strip only a verified overlap. The translator and history need
        // every new word, including earlier clauses of a long final.
        let first = skip
        let from = first == 0 ? text.startIndex : units[first].start
        let candidate = String(text[from...])
        let visible = Signature(units[first...])
        // For "A. B. C." displaying "C.", recognize both "B. C." and
        // "B. C. D." after a window shift. A changed word must still pass.
        let rolling: (prefix: Signature, full: Signature)?
        if first > 1, units[first - 1].closed,
           let boundary = units[..<(first - 1)].lastIndex(where: { $0.closed }) {
            rolling = (Signature(units[(boundary + 1)..<first]), Signature(units[(boundary + 1)...]))
        } else { rolling = nil }
        let span = Span(start: start, end: end, final: final, full: full, visible: visible,
                        consumed: skip == 0 ? nil : Signature(units.prefix(skip)), rolling: rolling)
        var line = Line(text: candidate, start: start, end: end, confidence: confidence, isFinal: final)
        // A cumulative window can have the same start even after an entire
        // sentence has been consumed. Only reuse identity for real revisions.
        if let prior, let shown, start < prior.end, end > prior.start,
           start <= prior.start + 0.08 || prior.end - start >= (prior.end - prior.start) * 0.5 || completesPrefix {
            let advanced = skip > 0 && [prior.full, prior.visible, prior.rolling?.full]
                .contains(where: { $0 == span.consumed })
            if !advanced { line.id = shown.id }
        }
        if final { return show(line, span: span, now: now) }

        let closed = last.closed
        let longEnough = visible.count >= (spaced ? 4 : 7)
        let since = burst.flatMap { $0.end > start ? $0.since : nil } ?? now
        // Incomplete endings cancel the pending line, not the whole burst.
        burst = longEnough ? (since, end) : nil
        if !closed && spaced {
            let dangling = language == .russian ? Self.russianDangling : Self.englishDangling
            guard !dangling.contains(last.key), last.key.last?.isNumber != true,
                  visible.count > 1 || last.key.count >= 2 else { pending = nil; return nil }
        }
        let same = pending.map { $0.span.visible == visible && $0.line.end > start } ?? false
        pending = (line, span)
        // Metadata and punctuation revisions keep the earliest deadline.
        // Keep long stretches of continuous revisions from starving display.
        let target = closed ? now + 0.016 : longEnough ? min(now + 0.08, since + 0.38) : now + 0.50
        let deadline = max(target, shownAt + (closed ? 0.10 : 0.42))
        due = same ? min(due, deadline) : deadline
        return same ? tick(now: now) : nil
    }

    mutating func tick(now: Double) -> Line? {
        guard now >= due, let pending else { return nil }
        return show(pending.line, span: pending.span, now: now)
    }

    private mutating func show(_ line: Line, span: Span, now: Double) -> Line {
        pending = nil
        burst = nil
        confirmed = nil
        shown = line
        prior = span
        shownAt = now
        return line
    }
}
