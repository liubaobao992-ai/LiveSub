import AVFoundation
import NaturalLanguage

/// Scores hypotheses from real per-locale acoustic models for the SAME sound.
/// This is a heuristic, not a calibrated language probability.
struct SpokenChoice {
    struct Proposal {
        let language: SourceLanguage
        let line: SubtitleFilter.Line
        let confidence: Double?
        let final: Bool
        let score: Double
        init(language: SourceLanguage, line: SubtitleFilter.Line, confidence: Double?, final: Bool) {
            self.language = language
            self.line = line
            self.confidence = confidence
            self.final = final
            score = Self.rank(language: language, line: line, confidence: confidence, final: final)
        }

        private static func rank(language: SourceLanguage, line: SubtitleFilter.Line, confidence: Double?, final: Bool) -> Double {
            let letters = line.text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
            guard !letters.isEmpty else { return 0 }
            let expected = letters.filter { c in
                switch language {
                case .english: (65...90).contains(c.value) || (97...122).contains(c.value)
                case .russian: (0x0400...0x052f).contains(c.value)
                case .japanese: (0x3040...0x30ff).contains(c.value) || (0x3400...0x9fff).contains(c.value)
                case .korean: (0xac00...0xd7af).contains(c.value) || (0x1100...0x11ff).contains(c.value)
                }
            }
            let density = Double(expected.count) / Double(letters.count)
            // Multilingual acoustic models often transcribe clear English in
            // Latin script even in Japanese and Korean mode.
            let shortPartial = !final && confidence == nil && letters.count < 8
            guard density >= (shortPartial ? 0.90 : 0.75) else { return 0 }
            if let confidence, !confidence.isFinite || confidence < 0.33 { return 0 }
            let length = min(1, Double(letters.count) / ([.english, .russian].contains(language) ? 11 : 6))
            let code = language.locale.language.languageCode?.identifier
            let matches = letters.count >= 4 && NLLanguageRecognizer.dominantLanguage(for: line.text)?.rawValue == code
            let acoustic = min(1, max(0, confidence ?? 0.45))
            let syllabaryOnly = language == .japanese && letters.allSatisfy { (0x30a0...0x30ff).contains($0.value) }
            let punctuation = line.text.last.map { ".?!。？！".contains($0) } ?? false
            let coherence = (syllabaryOnly ? -0.095 : 0.0) + (punctuation ? 0.04 : 0)
            return coherence + 0.64 * acoustic + 0.14 * density + 0.14 * length + (matches ? 0.05 : 0) + (final ? 0.03 : 0)
        }
    }
    private var candidates: [SourceLanguage:Proposal] = [:]
    private var due = Double.infinity
    private(set) var selected: SourceLanguage?
    private var priorEnd = -Double.infinity, priorScore = 0.0
    private var priorFinal = false

    mutating func propose(_ p: Proposal, at now: Double) {
        guard p.line.start.isFinite, p.line.end.isFinite, p.line.end >= p.line.start,
              p.line.end >= priorEnd - 0.04, p.line.text.contains(where: { $0.isLetter }) else { return }
        if let old = candidates[p.language] {
            // The final alignment can move back by one or two 20 ms
            // packets. Its provisional predecessor is no longer displayable.
            let realigned = p.final && !old.final && p.score > 0 &&
                p.line.end >= old.line.end - 0.04 && p.line.end > old.line.start &&
                p.line.start < old.line.end
            if old.line.end > p.line.end && !realigned { return }
            if old.line.end == p.line.end && old.final && !p.final { return }
        }
        let letterCount = p.line.text.filter(\.isLetter).count
        // A lone phonetic guess can beat the actual language by hundreds
        // of milliseconds. A confirmed short answer is still eligible.
        let weakFragment = !p.final && p.confidence == nil && letterCount <= 3
            && (selected != p.language || letterCount < 2)
        if p.score == 0 || weakFragment {
            if let previous = candidates[p.language], previous.line.end <= p.line.end { candidates[p.language] = nil }
            if candidates.isEmpty { due = .infinity }
            return
        }
        candidates[p.language] = p
        // Collect alternatives briefly. Never slide the deadline on every revision.
        let continuing = selected == p.language && p.line.start < priorEnd && p.line.end < priorEnd + 1.0
        let short = !p.final && letterCount <= 3
        let delay: Double
        if !p.final && selected != p.language && p.confidence == nil &&
           (letterCount <= 5 || (p.score < 0.58 && letterCount <= 15)) { delay = 0.62 }
        else if p.final && letterCount <= 2 && p.score < 0.79 { delay = 0.38 }
        else if p.final && p.score >= 0.83 { delay = 0 }
        else if p.final { delay = (p.confidence ?? 0.45) >= 0.68 ? 0.055 : 0.145 }
        else if continuing { delay = 0.045 }
        else if short { delay = selected == p.language ? 0.14 : 0.51 }
        else if p.score >= 0.61 && letterCount >= 8 { delay = 0.08 }
        else { delay = p.score >= 0.60 ? 0.14 : 0.22 }
        due = min(due, now + delay)
    }

    var strongFinal: Bool {
        candidates.values.contains { $0.final && $0.score >= 0.83 }
    }
    mutating func discardPending() { candidates.removeAll(); due = .infinity }

    mutating func take(at now: Double, force: Bool = false, allows: (Proposal) -> Bool = { _ in true }) -> Proposal? {
        guard (force || now >= due), !candidates.isEmpty else { return nil }
        defer { candidates.removeAll(keepingCapacity: true); due = .infinity }
        // Reject unusable and stale competitors BEFORE picking a winner.
        // An ineligible high score must never swallow the valid runner-up.
        let viable = candidates.filter { language, p in
            guard allows(p), p.line.end >= priorEnd - 0.04 else { return false }
            if let selected, language != selected, p.line.end < priorEnd + 1.8,
               p.score < 0.58, p.line.text.filter(\.isLetter).count <= 3 { return false }
            if let selected, language != selected, p.line.start < priorEnd,
               p.line.end < priorEnd + 0.75 {
                return p.final && !priorFinal && p.score >= priorScore + 0.10
            }
            return true
        }
        let latest = viable.values.map(\.line.end).max() ?? 0
        var best: Proposal?, strength = -1.0
        for language in SourceLanguage.allCases {
            guard let p = viable[language], p.line.end >= latest - 1.0 else { continue }
            let value = p.score
            let bonus = selected == language && p.line.end - priorEnd < 2.5 ? 0.06 : 0
            if value + bonus > strength { best = p; strength = value + bonus }
        }
        guard let winner = best, strength >= 0.34 else { return nil }
        selected = winner.language
        priorScore = winner.score
        priorFinal = winner.final
        priorEnd = max(priorEnd, winner.line.end)
        return winner
    }
}

/// Per-recognizer loss budget. The same packet may be rejected by several
/// language queues. Summing them would amplify a brief scheduling delay.
struct FeedRecovery {
    private var previous = 0
    private var opened = -Double.infinity
    private var burst = 0
    private var allowed = -Double.infinity
    mutating func observe(total: Int, at time: Double) -> Bool {
        let delta = total - previous
        previous = total
        if delta < 0 || time < allowed { burst = 0; return false }
        guard delta > 0 else { return false }
        if time - opened > 0.75 { burst = 0; opened = time }
        burst += delta
        guard burst >= 12 else { return false }
        burst = 0
        allowed = time + 5
        return true
    }
}

struct LaneRecovery {
    private var monitors: [SourceLanguage: FeedRecovery] = [:]

    mutating func observe(_ language: SourceLanguage, total: Int, at now: Double) -> Bool {
        monitors[language, default: FeedRecovery()].observe(total: total, at: now)
    }
}

@MainActor final class SpeechRouter {
    var onCaption: ((CaptionEntry) -> Void)?
    var onUpdate: ((String,String?,Bool) -> Void)?
    var onTranslationExpired: (() -> Void)?
    var onError: ((String) -> Void)?
    #if DEBUG
    var testCandidate: ((SpokenChoice.Proposal) -> Void)?
    #endif
    var onSelection: ((SourceLanguage?) -> Void)?
    private var engines: [SourceLanguage:LanguageEngine] = [:]
    private var chooser = SpokenChoice()
    private var selected: SourceLanguage?
    private var lastAccepted: (SourceLanguage, SubtitleFilter.Line)?
    private var recovery = LaneRecovery()
    private(set) var overloadRestarts = 0
    private var lastProgress = Double.nan
    private var session = 0
    private var starting: LanguageEngine?
    private var clock: Double { ProcessInfo.processInfo.systemUptime }
    var languages: [SourceLanguage] { SourceLanguage.allCases.filter { engines[$0] != nil } }
    var droppedPackets: Int { engines.values.reduce(0) { $0+$1.droppedPackets } }
    var modelName: String { languages.compactMap { engines[$0]?.modelName }.joined(separator: " / ") }
    #if DEBUG
    var counters: String {
        languages.compactMap { language -> String? in
            guard let e = engines[language] else { return nil }
            let code = language.locale.language.languageCode?.identifier ?? "?"
            return "\(code)=\(e.rawResults)/\(e.emptyResults)/\(e.staleResults)/\(e.proposals)/\(e.droppedPackets)/\(e.timeouts)/\(e.failures)/\(e.lagResets)"
        }.joined(separator: " ")
    }
    #endif
    var translationIssue: String? { selected.flatMap { engines[$0]?.translationIssue } }
    var translateEnabled = false {
        didSet {
            guard oldValue != translateEnabled else { return }
            for engine in engines.values { engine.translateEnabled = translateEnabled }
            if let selected, let engine = engines[selected], engine.onProposal != nil { engine.replayCurrent() }
        }
    }

    func start(translate: Bool, languages: [SourceLanguage]) async throws {
        stop()
        translateEnabled = translate
        let id = session
        var failure: Error = LanguageFailure.missing
        let multiple = languages.count > 1
        for language in languages {
            guard session == id, !Task.isCancelled else { throw CancellationError() }
            let candidate = LanguageEngine()
            starting = candidate
            if multiple {
                candidate.onProposal = { [weak self] line, confidence, final in
                    guard let self, self.session == id, self.engines[language] != nil else { return }
                    let proposal = SpokenChoice.Proposal(language: language, line: line, confidence: confidence, final: final)
                    #if DEBUG
                    self.testCandidate?(proposal)
                    #endif
                    self.chooser.propose(proposal, at: self.clock)
                }
            }
            candidate.onCaption = { [weak self] entry in
                guard let self, self.session == id, self.selected == language else { return }
                self.onCaption?(entry)
            }
            candidate.onUpdate = { [weak self] text, chinese, pending in
                guard let self, self.session == id, self.selected == language else { return }
                if chinese == nil { self.lastProgress = self.clock }
                self.onUpdate?(text, chinese, pending)
            }
            candidate.onTranslationExpired = { [weak self] in
                guard let self, self.session == id, self.selected == language else { return }
                self.onTranslationExpired?()
            }
            candidate.onError = { [weak self, weak candidate] issue in
                guard let self, self.session == id, let candidate else { return }
                if candidate.translationIssue != nil {
                    if self.selected == language { self.onError?(issue) }
                    return
                }
                self.engines[language] = nil
                self.chooser = SpokenChoice()
                if self.selected == language { self.selected = nil; self.onSelection?(nil) }
                if self.engines.isEmpty { self.onError?(issue) }
                else if self.starting == nil, self.engines.count == 1, let remaining = self.engines.keys.first {
                    self.engines[remaining]?.onProposal = nil
                    self.selected = remaining
                    self.onSelection?(remaining)
                }
            }
            do {
                try await candidate.start(translate: translate, language: language)
                guard session == id, !Task.isCancelled else { candidate.stop(); throw CancellationError() }
                engines[language] = candidate
            } catch {
                candidate.stop()
                guard session == id, !Task.isCancelled else { throw CancellationError() }
                failure = error
            }
            starting = nil
        }
        guard !engines.isEmpty else { throw failure }
        if engines.count == 1, let language = engines.keys.first {
            engines[language]?.onProposal = nil
            selected = language
            onSelection?(language)
        }
    }

    func push(_ sample: CMSampleBuffer) {
        for engine in engines.values { engine.push(sample) }
    }

    @discardableResult
    func pushBatch(_ batch: [CMSampleBuffer], digitalSilence: Double) -> Bool {
        guard !batch.isEmpty else { return false }
        // A digital zero tail is stronger evidence of an edit than an
        // ordinary low-level gap. Do not use the faster boundary for soft PCM.
        earlyBoundary = digitalSilence >= 0.14 && engines.values.allSatisfy(\.usesDictation)
        // AudioInbox enforces <=650 ms of queued PCM. Beyond this many
        // consecutive seconds of exact zeros the entire batch is silence.
        if digitalSilence >= 3.15 || (digitalSilence >= 0.72 && earlyBoundary) {
            for engine in engines.values { engine.omittedSilence() }
            return false
        }
        for sample in batch { push(sample) }
        return true
    }

    private var settled = -Double.infinity
    private var earlyBoundary = false
    func tick(lastSignal: Double? = nil) {
        let now = clock
        for (language, engine) in engines {
            if recovery.observe(language, total: engine.droppedPackets, at: now) {
                overloadRestarts += 1
                engine.reset(keepIdle: true, preserveTime: true)
                if lastAccepted?.0 == language { lastAccepted = nil }
            } else {
                engine.advance(at: now)
            }
        }
        // A continuous music bed can hide every natural pause. Give the
        // recognizers a boundary when none has produced a usable line.
        if lastSignal.map({ now - $0 < 0.20 }) != true || !lastProgress.isFinite {
            lastProgress = now
        } else if now - lastProgress >= 4.8 {
            lastProgress = now
            for engine in engines.values { engine.settleIfQuiet(at: now) }
        }
        if let signal = lastSignal, signal > settled, now - signal >= (earlyBoundary ? 0.135 : 0.23), now - signal < 0.70 {
            settled = signal
            for engine in engines.values { engine.settlePause() }
        }
        // At a detected pause incomplete phonetic fragments can race the
        // actual final result. Keep the batch, and let a strong final win early.
        if let lastSignal, (0.135..<0.38).contains(now - lastSignal),
           !chooser.strongFinal { return }
        var next = chooser
        let proposal = next.take(at: now, force: engines.count == 1) { proposal in
            engines[proposal.language]?.allows(proposal.line) == true
        }
        guard let proposal else { chooser = next; return }
        if let winner = engines[proposal.language], winner.allows(proposal.line) {
            chooser = next
            if selected != proposal.language {
                if let selected { engines[selected]?.deselect() }
                selected = proposal.language
                onSelection?(proposal.language)
            }
            winner.translateEnabled = translateEnabled
            if lastAccepted?.0 == selected && lastAccepted?.1 == proposal.line { return }
            lastAccepted = (proposal.language, proposal.line)
            lastProgress = now
            winner.accept(proposal.line)
        } else {
            chooser.discardPending()
        }
    }

    func reset(keepIdle: Bool = false) {
        earlyBoundary = false
        lastProgress = .nan
        settled = -Double.infinity
        lastAccepted = nil
        chooser = SpokenChoice()
        for engine in engines.values { engine.reset(keepIdle: keepIdle) }
        if engines.count > 1 { selected = nil; onSelection?(nil) }
    }
    func expireCaption(afterSilence: Bool = false) {
        chooser = SpokenChoice()
        lastAccepted = nil
        for engine in engines.values { engine.expireCaption(afterSilence: afterSilence) }
        if afterSilence && engines.count > 1 { selected = nil; onSelection?(nil) }
    }
    func stop() {
        earlyBoundary = false
        lastProgress = .nan
        recovery = LaneRecovery()
        overloadRestarts = 0
        settled = -Double.infinity
        lastAccepted = nil
        session += 1
        starting?.stop(); starting = nil
        for engine in engines.values { engine.stop() }
        engines.removeAll()
        chooser = SpokenChoice()
        selected = nil
    }
}
