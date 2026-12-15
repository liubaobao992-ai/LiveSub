import Foundation

/// Only accepted results, never competing language hypotheses or audio.
struct CaptionHistory {
    private(set) var entries: [CaptionEntry] = []
    private(set) var bytes = 0
    private(set) var version = 0
    private var clearedID: UUID?
    static let byteLimit = 2 * 1024 * 1024
    var copyText: String { entries.map(\.copyText).joined(separator: "\n\n") }

    mutating func record(_ event: CaptionEntry) {
        guard event.id != clearedID else { return }
        if let index = entries.lastIndex(where: { $0.id == event.id }) {
            let old = entries[index]
            bytes -= old.byteCount
            entries[index] = event
            entries[index].receivedAt = old.receivedAt
            // Replaying the same source on a mode change is not a correction.
            if old.original == event.original && event.chinese == nil {
                entries[index].chinese = old.chinese
            }
            bytes += entries[index].byteCount
        } else {
            entries.append(event)
            bytes += event.byteCount
        }
        while bytes > Self.byteLimit || entries.count > 500 {
            bytes -= entries.removeFirst().byteCount
        }
        version &+= 1
    }

    mutating func clear() {
        // The last recognizer request can still complete after "清空记录".
        if let last = entries.last { clearedID = last.id }
        entries.removeAll(keepingCapacity: false)
        bytes = 0
        version &+= 1
    }
}
