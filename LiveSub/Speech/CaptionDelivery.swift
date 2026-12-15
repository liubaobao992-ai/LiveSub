import Foundation

/// Presentation runs on uptime, independently of the recognizer's audio clock.
struct CaptionDelivery {
    private(set) var current: CaptionEntry?
    private(set) var queue: [CaptionEntry] = []
    private(set) var revision = 0
    private var updated = 0.0
    private var silence = false
    private var catchingUp = false
    private var backlogSince: Double?

    var pending: Bool { queue.last?.pending ?? current?.pending ?? false }
    var original: String { current?.original ?? "" }
    var chinese: String? { current?.chinese }
    var minimumDwell: Double {
        let text = chinese ?? original
        return min(3.2, max(1.6, 0.9 + Double(text.count) * (chinese == nil ? 0.055 : 0.105)))
    }

    private mutating func present(_ entry: CaptionEntry, at now: Double) {
        current = entry
        updated = now
        revision &+= 1
    }

    mutating func receive(_ event: CaptionEntry) {
        let now = event.receivedAt
        silence = false
        var next = event
        if let shown = current, shown.id == event.id {
            next.receivedAt = shown.receivedAt
            // A source correction is immediate. Retain the last usable Chinese
            // until its replacement arrives, even in Chinese-only mode.
            next.chinese = event.chinese ?? shown.chinese
            if next.chinese != shown.chinese || (next.chinese == nil && next.original != shown.original) {
                updated = now
            }
            current = next
        } else if let index = queue.firstIndex(where: { $0.id == event.id }) {
            next.receivedAt = queue[index].receivedAt
            next.chinese = event.chinese ?? queue[index].chinese
            queue[index] = next
        } else {
            // TranslationQueue cancels unfinished requests when a different
            // utterance takes over. Never leave a cancelled head blocking FIFO.
            translationExpired()
            if current == nil || (current?.chinese == nil && event.pending && queue.isEmpty) {
                present(next, at: now)
                return
            }
            backlogSince = backlogSince ?? now
            queue.append(next)
            if queue.count > 2 { queue.removeFirst() }
        }
        advance(at: now)
    }

    mutating func translationExpired() {
        current?.pending = false
        queue.removeAll { $0.pending && $0.chinese == nil }
        for index in queue.indices { queue[index].pending = false }
        if queue.isEmpty { backlogSince = nil }
    }

    // Retire the audio context immediately, but let a late translation finish
    // its reading interval. An unrelated visual timeout must not reset ASR.
    mutating func expireIfNeeded(now: Double, enteringSilence: Bool) -> Bool {
        if enteringSilence {
            silence = true
            translationExpired()
        }
        advance(at: now)
        return enteringSilence
    }

    @discardableResult
    mutating func advance(at now: Double) -> Bool {
        guard current != nil else { return false }
        let age = now - updated
        if let head = queue.first {
            let delayed = now - (backlogSince ?? head.receivedAt) >= 2.5
            guard age >= (delayed || catchingUp ? 1 : minimumDwell) else { return false }
            if delayed, queue.count > 1, let last = queue.last, !last.pending || last.chinese != nil {
                queue.removeFirst()
            }
            if let ready = queue.first, !ready.pending || ready.chinese != nil {
                catchingUp = delayed
                present(queue.removeFirst(), at: now)
                backlogSince = queue.first?.receivedAt
                return true
            }
            // While a replacement is in flight, retain the readable pair.
            return false
        }
        if (silence && age >= minimumDwell) || (age >= 4.5 && !pending) {
            clear()
            return true
        }
        return false
    }

    mutating func clear() {
        current = nil
        queue.removeAll()
        silence = false
        catchingUp = false
        backlogSince = nil
        updated = 0
    }
}
