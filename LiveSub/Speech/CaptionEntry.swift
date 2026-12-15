import Foundation

/// One accepted utterance. Audio offsets belong to the recognizer timeline,
/// receivedAt to system uptime. A correction keeps the ID and first arrival.
struct CaptionEntry: Identifiable, Equatable {
    let id: UUID
    let language: SourceLanguage
    let start: Double
    let end: Double
    var receivedAt: Double
    let original: String
    var chinese: String?
    var pending: Bool

    init(_ line: SubtitleFilter.Line, language: SourceLanguage, translation: String?,
         pending: Bool, now: Double) {
        id = line.id
        self.language = language
        start = line.start
        end = line.end
        receivedAt = now
        original = line.text
        let text = translation?.trimmingCharacters(in: .whitespacesAndNewlines)
        chinese = text?.isEmpty == false ? text : nil
        self.pending = pending
    }

    var byteCount: Int { original.utf8.count + (chinese?.utf8.count ?? 0) }
    var copyText: String { [chinese, original].compactMap { $0 }.joined(separator: "\n") }

    func lines(_ mode: CaptionMode) -> (String, String?) {
        if mode == .original { return (original, nil) }
        if let chinese { return (chinese, mode == .both ? original : nil) }
        return (mode == .chinese ? "" : original, nil)
    }
}
