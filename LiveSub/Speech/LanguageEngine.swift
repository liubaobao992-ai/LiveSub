import AVFoundation
import Speech
import Translation

/// Retry only new, live phrases after a service failure. Never build an
/// offline backlog or require a new screen-sharing session for a timeout.
struct TranslationRecovery {
    private var nextAttempt = -Double.infinity
    private var delay = 1.0
    func ready(at now: Double) -> Bool { now >= nextAttempt }
    mutating func failed(at now: Double) {
        nextAttempt = now + delay
        delay = min(delay * 2, 8)
    }
}

/// A slow translation may safely fill a growing phrase only if its source
/// is still a complete prefix of the accepted phrase at the same audio span.
enum TranslationDelivery {
    static func sameSpan(_ first: SubtitleFilter.Line, _ second: SubtitleFilter.Line) -> Bool {
        first.id == second.id && first.start < second.end && second.start < first.end && abs(first.start - second.start) <= 0.12
    }

    static func usable(_ result: SubtitleFilter.Line, for latest: SubtitleFilter.Line) -> Bool {
        if result == latest { return true }
        guard sameSpan(result, latest), result.end <= latest.end,
              latest.end - result.end <= 1.15 else { return false }
        let old = result.key, new = latest.key
        guard old.count > 1, new.hasPrefix(old) else { return false }
        guard let following = new.dropFirst(old.count).first else { return true }
        return following.isWhitespace || following.isPunctuation ||
            old.unicodeScalars.contains { (0x3040...0x9fff).contains($0.value) || (0xac00...0xd7af).contains($0.value) }
    }
}

/// One active translation and at most one newer source. The owner cancels
/// the service request when enqueue returns true.
struct TranslationQueue {
    typealias Line = SubtitleFilter.Line
    private var active: Line?
    private var started = 0.0
    private(set) var latest: Line?

    mutating func enqueue(_ line: Line, at now: Double) -> Bool {
        latest = line
        // Compare against the request actually being translated, not the
        // preceding revision. Keep its original timeout while it can still
        // deliver a complete prefix. A different utterance takes over now.
        guard let active, !TranslationDelivery.usable(active, for: line) else { return false }
        guard !TranslationDelivery.sameSpan(active, line) || now - started > 0.65 else { return false }
        self.active = nil
        return true
    }

    mutating func begin(at now: Double) -> Line? {
        guard active == nil, let latest else { return nil }
        active = latest
        started = now
        return latest
    }

    // After complete(), latest is non-nil only for an unfinished expansion.
    func translated(_ line: Line, text: String, language: SourceLanguage, at now: Double) -> CaptionEntry {
        CaptionEntry(latest ?? line, language: language, translation: text, pending: latest != nil, now: now)
    }

    mutating func complete(at now: Double) -> Line? {
        guard let active, let latest else { return nil }
        self.active = nil
        if latest == active {
            self.latest = nil
            return active
        }
        guard now - started >= 0.42, TranslationDelivery.usable(active, for: latest) else { return nil }
        return active
    }
}

/// Receipt of another interim is not necessarily new speech. Only keep an
/// in-memory fingerprint. Music alone never qualifies as an overdue result.
struct RecognitionProgress {
    private var fingerprint: Int?
    private(set) var changed = -Double.infinity
    private(set) var provisional: Double?
    private var lateSince: Double?
    private var lateCount = 0
    private var lastLate = -Double.infinity
    private(set) var needsRecovery = false

    mutating func observe(_ text: String, final: Bool, late: Bool, at now: Double) {
        let words = text.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !words.isEmpty else { return }
        if late {
            if now - lastLate > 2 { lateSince = nil; lateCount = 0 }
            lateSince = lateSince ?? now
            lateCount += 1
            lastLate = now
            needsRecovery = lateCount >= 3 && now - (lateSince ?? now) >= 1.2
            return
        }
        lateCount = 0
        lateSince = nil
        needsRecovery = false
        let key = words.hashValue
        if key != fingerprint || final {
            changed = now
            provisional = final ? nil : now
            fingerprint = final ? nil : key
        }
    }

    mutating func settled() { provisional = nil }
}

@MainActor
final class LanguageEngine {
    var onCaption: ((CaptionEntry) -> Void)?
    var onUpdate: ((String, String?, Bool) -> Void)?
    var onTranslationExpired: (() -> Void)?
    var onProposal: ((SubtitleFilter.Line, Double?, Bool) -> Void)?
    var onError: ((String) -> Void)?
    private(set) var translationIssue: String?
    private(set) var translationModel: ChineseModel?
    private(set) var droppedPackets = 0
    private(set) var rawResults = 0, staleResults = 0, emptyResults = 0
    private(set) var proposals = 0, timeouts = 0, failures = 0
    private(set) var modelName = ""
    var translateEnabled = false {
        didSet {
            guard oldValue != translateEnabled else { return }
            cancelTranslation()
            if onProposal == nil, input != nil, let line = filter.shown, isFresh(line) { publish(line) }
        }
    }

    private var epoch = 0
    private var model: RecognitionModel?
    var usesDictation: Bool {
        if case .dictation = model { return true }
        return false
    }
    private var language: SourceLanguage = .english
    private var input: PCMInput?
    private var analyzer: SpeechAnalyzer?
    private var feed: AsyncStream<AnalyzerInput>.Continuation?
    private var listener: Task<Void, Never>?
    private var restart: Task<Void, Never>?
    private var finishing: Task<Void, Never>?
    private var progress = RecognitionProgress()
    private var nextLagReset = -Double.infinity
    private(set) var lagResets = 0
    private var lastBoundary = -Double.infinity

    func settleIfQuiet(at now: Double) {
        guard now - progress.changed > 1.65, now - lastBoundary > 1.8 else { return }
        settlePause()
    }

    func advance(at now: Double) {
        if progress.needsRecovery && now >= nextLagReset && now - lastInput < 0.45 {
            nextLagReset = now + 12
            lagResets += 1
            reset(keepIdle: true, preserveTime: true)
            return
        }
        if let line = filter.tick(now: now) { publish(line) }
        // Background music can keep the amplitude above the silence threshold.
        // Finalize only an unchanging provisional result. Never gate quiet PCM.
        if let openHypothesis = progress.provisional, now - openHypothesis > 1.65, now - lastBoundary > 1.8,
           now - lastInput < 0.45 {
            settlePause()
        }
    }

    func settlePause() {
        // Native fast SpeechTranscriber results already provide incremental
        // boundaries. Forcing an early final here clipped soft trailing words.
        if case .speech = model { return }
        guard let analyzer, let input, finishing == nil, input.endTime > 0.35 else { return }
        progress.settled()
        lastBoundary = ProcessInfo.processInfo.systemUptime
        let token = epoch
        let end = CMTime(seconds: input.endTime - 0.04, preferredTimescale: 16000)
        finishing = Task { [weak self] in
            try? await analyzer.finalize(through: end)
            if let self, self.epoch == token { self.finishing = nil }
        }
    }
    private var filter = SubtitleFilter()
    private var session: TranslationSession?
    private var translating: Task<Void, Never>?
    private var translationDeadline: Task<Void, Never>?
    private var requests = TranslationQueue()
    private var requestID = 0
    private var retries = 0
    private var recovery = TranslationRecovery()
    private var lastInput = 0.0
    // Each new analyzer starts at local time zero. Map its results back to
    // the shared input timeline so other languages can keep playing.
    private(set) var timeOrigin = 0.0
    private var clearedThrough = -Double.infinity

    static func install(_ language: SourceLanguage) async throws {
        try await RecognitionModel.install(language)
    }

    func start(translate: Bool, language: SourceLanguage = .english) async throws {
        stop()
        self.language = language
        filter = SubtitleFilter(language: language)
        translateEnabled = translate
        let token = epoch
        var started = false
        defer { if !started && epoch == token { stop() } }
        let translation = await ChineseModel.check(language)
        let choices = await RecognitionModel.supported(language)
        try check(token)
        translationIssue = translation.issue
        translationModel = translation.model
        var attempted = false
        for choice in choices where await choice.hasLocalAssets() {
            let module = choice.makeModule(scored: onProposal != nil)
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
                continue
            }
            try check(token)
            attempted = true
            model = choice
            modelName = String(describing: type(of: module))
            input = PCMInput(target: format)
            let setup = begin(module, token: token)
            do {
                try await setup()
                try check(token)
                #if DEBUG
                if CommandLine.arguments.contains("--mixed-check") {
                    print("LSLANG prepared lang=\(language.locale.identifier) model=\(modelName)")
                }
                #endif
                started = true
                return
            } catch {
                #if DEBUG
                if CommandLine.arguments.contains("--mixed-check") {
                    let ns = error as NSError
                    print("LSLANG prepareError lang=\(language.locale.identifier) model=\(modelName) domain=\(ns.domain) code=\(ns.code)")
                }
                #endif
                try check(token)
                clearAnalysis()
            }
        }
        try check(token)
        if choices.isEmpty { throw LanguageFailure.unsupported }
        throw attempted ? LanguageFailure.analysis : LanguageFailure.missing
    }

    func push(_ sample: CMSampleBuffer) {
        guard input != nil else { return }
        // Local format/PTS repair must keep pace with the router's other
        // lanes. An upstream generation change resets all clocks together.
        if input?.needsReset(for: sample) == true { reset(keepIdle: true, preserveTime: true) }
        if analyzer == nil, let model {
            let token = epoch
            let setup = begin(model.makeModule(scored: onProposal != nil), token: token)
            restart = Task { [weak self] in
                do { try await setup() }
                catch { self?.fail(token, .analysis) }
            }
        }
        do {
            if let packet = try input?.convert(sample), let feed {
                if case .dropped = feed.yield(packet) { droppedPackets += 1 }
            }
            lastInput = ProcessInfo.processInfo.systemUptime
            if let line = filter.tick(now: lastInput) { publish(line) }
        } catch {
            fail(epoch, .audioFormat)
        }
    }

    /// Expire an old caption without interrupting the system speech session.
    /// Low amplitude by itself does not identify an actual stream discontinuity.
    func expireCaption(afterSilence: Bool = false) {
        guard let input else { return }
        clearedThrough = timeOrigin + input.endTime
        if afterSilence { self.input?.omittedSilence() }
        progress = RecognitionProgress()
        filter.expire()
        cancelTranslation(keepIdle: true)
    }

    func omittedSilence() { input?.omittedSilence() }

    func reset(keepIdle: Bool = false, preserveTime: Bool = false) {
        guard let target = input?.target else { return }
        let abandoned = requests.latest != nil
        timeOrigin = preserveTime ? timeOrigin + (input?.endTime ?? 0) : 0
        epoch += 1
        clearAnalysis(keepIdle: keepIdle)
        input = PCMInput(target: target)
        if abandoned { onTranslationExpired?() }
    }

    func stop() {
        epoch += 1
        clearAnalysis()
        model = nil
        input = nil
        timeOrigin = 0
        modelName = ""
        droppedPackets = 0
        nextLagReset = -Double.infinity; lagResets = 0
        rawResults = 0; staleResults = 0; emptyResults = 0
        proposals = 0; timeouts = 0; failures = 0
        translationIssue = nil
        translationModel = nil
        recovery = TranslationRecovery()
    }

    private func check(_ token: Int) throws {
        try Task.checkCancellation()
        guard token == epoch else { throw CancellationError() }
    }

    private func clearAnalysis(keepIdle: Bool = false) {
        progress = RecognitionProgress()
        lastBoundary = -Double.infinity
        finishing?.cancel()
        finishing = nil
        restart?.cancel()
        restart = nil
        listener?.cancel()
        listener = nil
        feed?.finish()
        feed = nil
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
        filter = SubtitleFilter(language: language)
        cancelTranslation(keepIdle: keepIdle)
        lastInput = 0
        clearedThrough = -Double.infinity
    }

    private func fail(_ token: Int, _ error: LanguageFailure) {
        guard token == epoch else { return }
        stop()
        onError?(error.localizedDescription)
    }

    // Create the bounded feed synchronously so the first packet after a route
    // change can be queued while the new analyzer prepares asynchronously.
    private func begin(_ module: any SpeechModule, token: Int) -> @MainActor () async throws -> Void {
        // Absorb a short scheduling hiccup when returning from the background.
        // A four-language dictation setup can spend over 640 ms finalizing.
        // Keep the newest 960 ms of 20 ms packets, with no extra playout delay.
        let pair = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(48))
        let options: SpeechAnalyzer.Options
        if #available(iOS 27, macOS 27, *), onProposal != nil {
            options = .init(priority: .userInitiated, modelRetention: .whileInUse, ignoresResourceLimits: true)
        } else {
            options = .init(priority: .userInitiated, modelRetention: .whileInUse)
        }
        let engine = SpeechAnalyzer(modules: [module], options: options)
        analyzer = engine
        feed = pair.continuation
        let format = input?.target
        return { [weak self] in
            try await engine.prepareToAnalyze(in: format)
            guard let self else { throw CancellationError() }
            try self.check(token)
            try await engine.start(inputSequence: pair.stream)
            try self.check(token)
            self.listener = Task { [weak self] in
                do {
                    if let speech = module as? SpeechTranscriber {
                        for try await item in speech.results {
                            guard !Task.isCancelled else { return }
                            self?.receive(item.text, item.range, item.isFinal, token)
                        }
                    } else if let fallback = module as? DictationTranscriber {
                        for try await item in fallback.results {
                            guard !Task.isCancelled else { return }
                            self?.receive(item.text, item.range, item.isFinal, token)
                        }
                    }
                } catch { }
                if !Task.isCancelled { self?.fail(token, .analysis) }
            }
        }
    }

    private func receive(_ text: AttributedString, _ range: CMTimeRange, _ final: Bool, _ token: Int) {
        guard epoch == token, let input else { return }
        rawResults += 1
        guard range.start.seconds.isFinite, range.end.seconds.isFinite,
              timeOrigin + range.end.seconds > clearedThrough else {
            staleResults += 1
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let transcript = String(text.characters)
        let late = input.endTime - range.end.seconds >= 3
        progress.observe(transcript, final: final, late: late, at: now)
        if late { staleResults += 1; return }
        if text.characters.isEmpty { emptyResults += 1 }
        var confidence: Double?
        if onProposal != nil {
            var mass = 0.0, count = 0
            for run in text.runs {
                if let value = run[AttributeScopes.SpeechAttributes.ConfidenceAttribute.self], value.isFinite, value > 0 {
                    let length = text[run.range].characters.filter { $0.isNumber || $0.isLetter }.count
                    mass += value * Double(length)
                    count += length
                }
            }
            confidence = count == 0 ? nil : mass / Double(count)
        }
        if let line = filter.submit(transcript, start: timeOrigin + range.start.seconds,
                                    end: timeOrigin + range.end.seconds, final: final, confidence: confidence,
                                    now: ProcessInfo.processInfo.systemUptime) {
            publish(line)
        } else if let onProposal, let shown = filter.confirmed, isFresh(shown) {
            onProposal(shown, confidence ?? shown.confidence, true)
        }
    }

    private func isFresh(_ line: SubtitleFilter.Line) -> Bool {
        guard let input else { return false }
        return timeOrigin + input.endTime - line.end < 3 && ProcessInfo.processInfo.systemUptime - lastInput < 3
    }

    private func publish(_ line: SubtitleFilter.Line) {
        guard isFresh(line) else { return }
        proposals += 1
        if let onProposal { onProposal(line, line.confidence, line.isFinal); return }
        accept(line)
    }

    func deselect() { cancelTranslation(keepIdle: true) }

    func allows(_ line: SubtitleFilter.Line) -> Bool { filter.shown == line && isFresh(line) }
    func replayCurrent() {
        if let line = filter.shown { accept(line) }
    }

    func accept(_ line: SubtitleFilter.Line) {
        guard allows(line) else { return }
        let translate = translateEnabled && translationModel != nil &&
            recovery.ready(at: ProcessInfo.processInfo.systemUptime)
        onCaption?(CaptionEntry(line, language: language, translation: nil, pending: translate,
                                now: ProcessInfo.processInfo.systemUptime))
        onUpdate?(line.text, nil, translate)
        guard translate, input != nil else { return }
        if requests.enqueue(line, at: ProcessInfo.processInfo.systemUptime) { cancelRequest() }
        translateNext()
    }

    private func cancelTranslation(keepIdle: Bool = false) {
        requests = TranslationQueue()
        cancelRequest(keepIdle: keepIdle)
    }

    private func cancelRequest(keepIdle: Bool = false) {
        let release = !keepIdle || translating != nil
        requestID &+= 1
        translationDeadline?.cancel()
        translationDeadline = nil
        translating?.cancel()
        translating = nil
        if release { session?.cancel(); session = nil }
        retries = 0
    }

    private func translateNext() {
        guard let translationModel, let line = requests.begin(at: ProcessInfo.processInfo.systemUptime) else { return }
        guard isFresh(line) else {
            requests = TranslationQueue()
            onTranslationExpired?()
            return
        }
        let token = epoch
        requestID &+= 1
        let request = requestID
        let cold = session == nil
        let translator = session ?? translationModel.installedSession(language)
        session = translator
        translationDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(cold ? 2350 : 1650)) } catch { return }
            guard let self, !Task.isCancelled, self.epoch == token, self.requestID == request else { return }
            self.timeouts += 1
            self.retryTranslation("离线翻译响应较慢，暂时显示原文，后续对白会自动重试。")
        }
        translating = Task { [weak self] in
            do {
                let response = try await translator.translate(line.text)
                guard let self, !Task.isCancelled, self.epoch == token, self.requestID == request else { return }
                self.retries = 0
                self.recovery = TranslationRecovery()
                self.translationIssue = nil
                self.translationDeadline?.cancel()
                self.translationDeadline = nil
                self.translating = nil
                if self.requests.complete(at: ProcessInfo.processInfo.systemUptime) == line, self.isFresh(line) {
                    // A usable prefix is still provisional. Keep the full
                    // accepted source in the UI and transcript while it grows.
                    let entry = self.requests.translated(line, text: response.targetText, language: self.language,
                                                         at: ProcessInfo.processInfo.systemUptime)
                    if let text = entry.chinese {
                        self.onCaption?(entry)
                        self.onUpdate?(line.text, text, entry.pending)
                    } else if !entry.pending { self.onTranslationExpired?() }
                } else if self.requests.latest == nil {
                    self.onTranslationExpired?()
                }
                self.translateNext()
            } catch {
                guard let self, !Task.isCancelled, self.epoch == token, self.requestID == request else { return }
                self.failures += 1
                self.retryTranslation("离线翻译暂不可用，后续对白会自动重试。若持续失败，请检查\(self.language.rawValue)和简体中文资源。")
            }
        }
    }

    private func retryTranslation(_ issue: String) {
        let latest = requests.latest
        let retry = retries == 0
        cancelTranslation()
        if retry, let latest, isFresh(latest) {
            retries = 1
            _ = requests.enqueue(latest, at: ProcessInfo.processInfo.systemUptime)
            translateNext()
            return
        }
        if retry { onTranslationExpired?(); return }
        translationIssue = issue
        recovery.failed(at: ProcessInfo.processInfo.systemUptime)
        onError?(issue)
    }
}
