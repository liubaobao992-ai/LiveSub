import SwiftUI
import AVKit


@MainActor final class LiveSession: ObservableObject {
    let picture = CaptionPicture()
    private let preferences: CaptionPreferences
    @Published private(set) var history = CaptionHistory()
    @Published private(set) var visible: CaptionEntry?
    func clearHistory() { history.clear() }
    private let webCaptions = SafariCaptions()
    struct ResourceStatus {
        let supported: Bool, recognition: Bool, translation: Bool
        let offered: ChineseModel?
    }
    @Published private(set) var inventory: [SourceLanguage:ResourceStatus] = [:]
    @Published private(set) var detected: SourceLanguage?
    @Published private(set) var runningLanguages: [SourceLanguage] = []
    var readyLanguages: [SourceLanguage] {
        SourceLanguage.allCases.filter { inventory[$0]?.recognition == true && (mode == .original || inventory[$0]?.translation == true) }
    }
    var language: SourceLanguage {
        selection ?? readyLanguages.first ?? SourceLanguage.allCases.first(where: { inventory[$0]?.recognition == true })
            ?? SourceLanguage.allCases.first(where: { inventory[$0]?.supported == true }) ?? .english
    }
    @Published var selection: SourceLanguage? {
        didSet {
            guard selection != oldValue else { return }
            preferences.language = selection
            updateAvailability()
            languageIssue = nil; notice = nil
            refresh()
            Task { await preflight() }
        }
    }
    @Published private(set) var recognitionSupported = true
    @Published private(set) var offered: ChineseModel?
    private var preflightNumber = 0
    var example: String {
        switch language {
        case .english: "Did you bring the tickets?"
        case .japanese: "切符は持ってきましたか？"
        case .korean: "표를 가져오셨나요?"
        case .russian: "Вы взяли билеты?"
        }
    }
    @Published var destination: CaptionDestination {
        didSet { preferences.destination = destination; refresh() }
    }
    @Published private(set) var safariConnected = false
    var safariLive: Bool { destination == .safari && job == .live }
    var foregroundLive: Bool { destination == .foreground && job == .live }
    private var needsPicture: Bool { job == .meter || (job == .live && destination == .pictureInPicture) }
    @Published var windowFirst: Bool { didSet { preferences.windowFirst = windowFirst } }
    @Published var mode: CaptionMode {
        didSet {
            preferences.mode = mode
            if !active { updateAvailability() }
            if mode == .original { captions.translationExpired() }
            engine.translateEnabled = mode != .original
            refresh()
        }
    }
    @Published var scale: Double { didSet { preferences.scale = scale; refresh() } }
    @Published var style: CaptionStyle { didSet { preferences.style = style; refresh() } }
    @Published var ratio: CaptionRatio { didSet { preferences.ratio = ratio; refresh() } }
    var previewRatio: CaptionRatio {
        destination == .pictureInPicture || job == .picture || job == .meter ? ratio : .standard
    }
    var displayMode: CaptionMode { languageIssue != nil && zh == nil ? .original : mode }
    @Published private(set) var job: LiveTest?
    @Published private(set) var state = "已停止"
    @Published private(set) var notice: String?
    @Published private(set) var languageIssue: String?
    @Published private(set) var samples = RunStats()
    @Published private(set) var isBackground = false
    @Published private(set) var translationReady: Bool?
    @Published private(set) var recognitionReady: Bool?
    @Published private(set) var running = false
    @Published private(set) var pip = false
    private var capture: CaptureSession?
    private var inbox = AudioInbox()
    private let engine = SpeechRouter()
    private var setup: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var serial = 0, receivedGen = 0
    private var captions = CaptionDelivery()
    private var zh: String? { captions.chinese }
    private var translating: Bool { captions.pending }
    private var began = 0.0, refreshAt = 0.0
    private var previousSound = false, previousBattery = false
    private var measurements = RunStats()
    private var lastDiagnostic = -1
    private var time: Double { ProcessInfo.processInfo.systemUptime }
    #if DEBUG
    private var fixture: FixtureServer?
    @Published private(set) var openingSample = false
    private var checkingWindow = false
    #endif

    var active: Bool { job != nil }
    var detail: String? {
        if let notice { return notice }
        if mode != .original, let languageIssue, job == .live { return languageIssue }
        return nil
    }

    init(preferences: CaptionPreferences = CaptionPreferences()) {
        self.preferences = preferences
        selection = preferences.language
        destination = preferences.destination
        mode = preferences.mode
        scale = preferences.scale
        style = preferences.style
        ratio = preferences.ratio
        windowFirst = preferences.windowFirst
        webCaptions.onFailure = { [weak self] in
            self?.stop("Safari 字幕连接未能建立。请重新开始或选择系统画中画。")
        }
        webCaptions.onFirstRead = { [weak self] in
            self?.safariConnected = true
            self?.trace("safari bridge active")
        }
        picture.onState = { [weak self] active, error in
            guard let self, self.active else { return }
            if active {
                self.pip = true
                self.measurements.window = true
                self.measurements.pipStart = self.time - self.measurements.started
                self.trace("pip started")
                self.refresh()
            } else { self.stop(error) }
        }
        engine.onSelection = { [weak self] choice in
            guard let self, self.job == .live else { return }
            self.detected = choice
            self.captions.translationExpired()
            self.languageIssue = self.engine.translationIssue
            if choice != nil { self.translationReady = self.languageIssue == nil }
            self.measurements.language = choice?.locale.identifier ?? "auto"
            self.runningLanguages = self.engine.languages
            self.refresh()
        }
        engine.onError = { [weak self] reason in
            guard let self, self.job == .live else { return }
            if let issue = self.engine.translationIssue {
                self.captions.translationExpired(); self.languageIssue = issue; self.translationReady = false
                self.trace("translationUnavailable=true")
                self.refresh()
            } else { self.stop(reason) }
        }
        engine.onTranslationExpired = { [weak self] in
            guard let self, self.job == .live, self.running, self.captions.pending else { return }
            self.captions.translationExpired()
            self.refresh()
        }
        engine.onCaption = { [weak self] entry in
            guard let self, self.job == .live, self.running else { return }
            if entry.chinese != nil, self.languageIssue != nil {
                self.languageIssue = nil
                self.translationReady = true
                self.trace("translationRecovered=true")
            }
            self.history.record(entry)
            self.captions.receive(entry)
            if entry.chinese != nil { self.measurements.chinese += 1 } else { self.measurements.original += 1 }
            self.refresh()
        }
    }

    private func updateAvailability() {
        let resource = inventory[language]
        recognitionSupported = resource?.supported ?? true
        recognitionReady = resource?.recognition
        translationReady = resource?.translation
        offered = resource?.offered
    }

    func preflight() async {
        guard !active else { return }
        preflightNumber += 1
        let number = preflightNumber
        var found: [SourceLanguage:ResourceStatus] = [:]
        var retried = false
        for input in SourceLanguage.allCases {
            var translation = await ChineseModel.check(input)
            if !retried && translation.issue != nil && (inventory.isEmpty || inventory[input]?.translation == true) {
                retried = true
                try? await Task.sleep(for: .milliseconds(250))
                guard !active, number == preflightNumber, !Task.isCancelled else { return }
                translation = await ChineseModel.check(input)
            }
            let available: ChineseModel?
            if let present = translation.model { available = present }
            else { available = await ChineseModel.offered(input) }
            let candidates = await RecognitionModel.supported(input)
            var ok = false
            for model in candidates where await model.hasLocalAssets() { ok = true; break }
            guard !active, number == preflightNumber, !Task.isCancelled else { return }
            found[input] = .init(supported: !candidates.isEmpty, recognition: ok, translation: translation.issue == nil, offered: available)
            trace("resources language=\(input.locale.identifier) recognition=\(ok) supported=\(!candidates.isEmpty) zh=\(translation.issue == nil) offered=\(available?.rawValue ?? "none")")
        }
        inventory = found
        updateAvailability()
        refresh()
    }

    func start(_ kind: LiveTest = .live) {
        guard !active else { return }
        serial += 1
        let token = serial
        began = time; refreshAt = 0
        job = kind; notice = nil; languageIssue = nil
        previousSound = false; receivedGen = 0; lastDiagnostic = -1
        inbox = AudioInbox()
        measurements = RunStats()
        measurements.language = selection?.locale.identifier ?? "auto"
        measurements.mode = kind == .live ? destination.title : kind.rawValue; measurements.started = began
        samples = measurements
        previousBattery = UIDevice.current.isBatteryMonitoringEnabled
        UIDevice.current.isBatteryMonitoringEnabled = true
        if kind == .picture {
            running = true
            beginLoop(token)
            return
        }
        #if canImport(ScreenCaptureKit) && !targetEnvironment(simulator)
        guard #available(iOS 27, *) else { stop("跨 App 取音需要 iOS 27 真机。"); return }
        state = kind == .live ? "正在准备识别" : "等待授权"
        refresh()
        setup = Task { [weak self] in
            guard let self else { return }
            if kind == .live {
                let chosen = self.selection.map { [$0] } ?? self.readyLanguages
                do { try await self.engine.start(translate: self.mode != .original, languages: chosen) }
                catch {
                    guard token == self.serial else { return }
                    self.stop(error.localizedDescription)
                    return
                }
                guard token == self.serial else { return }
                self.engine.translateEnabled = self.mode != .original
                self.languageIssue = self.engine.translationIssue
                if self.detected != nil { self.translationReady = self.languageIssue == nil }
                self.recognitionReady = true
                self.runningLanguages = self.engine.languages
                self.measurements.recognizer = self.engine.modelName
                self.measurements.ready = self.time - self.began
            }
            guard token == self.serial, !Task.isCancelled else { return }
            // Present PiP while our scene is foreground-active. The full-screen
            // picker can leave an app inactive for several frames on iOS 27.
            if self.needsPicture && self.windowFirst {
                self.state = "正在打开画中画"; self.refresh()
                self.picture.start()
                while !self.pip && self.serial == token && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(60))
                }
                guard self.serial == token, !Task.isCancelled else { return }
                try? await Task.sleep(for: .milliseconds(350))
                guard self.serial == token, self.pip, !Task.isCancelled else { return }
            }
            guard UIApplication.shared.applicationState == .active else {
                self.stop("请在随声字幕前台完成屏幕共享授权。")
                return
            }
            #if DEBUG
            if self.checkingWindow {
                self.trace("windowTest beforePicker pip=\(self.pip) safari=\(self.safariLive)")
                return
            }
            #endif
            self.state = "等待授权"; self.refresh()
            guard token == self.serial, self.active, !Task.isCancelled else { return }
            let source = DisplayAudio(self.inbox) { [weak self] failure in
                guard let self, token == self.serial else { return }
                if let failure { self.stop(failure); return }
                if self.safariLive {
                    do { try self.webCaptions.start() }
                    catch { self.stop("无法启动 Safari 本机连接，请重试。"); return }
                }
                self.running = true
                self.began = self.time
                self.trace("capture started pip=\(self.pip) active=\(UIApplication.shared.applicationState == .active)")
                self.beginLoop(token)
            }
            self.capture = source
            source.present()
        }
        #else
        stop("跨 App 取音需要 iOS 27 真机。可单独测试画中画。")
        #endif
    }

    private func beginLoop(_ token: Int) {
        tick()
        guard token == serial else { return }
        if job == .picture {
            picture.start()
        } else if needsPicture && !pip {
            Task { [weak self] in
                for _ in 0..<60 {
                    guard self?.serial == token else { return }
                    if UIApplication.shared.applicationState == .active {
                        try? await Task.sleep(for: .milliseconds(650))
                        guard self?.serial == token else { return }
                        if UIApplication.shared.applicationState == .active {
                            self?.picture.start()
                            return
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if self?.serial == token { self?.stop("等待系统授权窗口关闭超时。请留在此页重试。") }
            }
        }
        guard serial == token else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled, let self, token == self.serial {
                try? await Task.sleep(for: .milliseconds(self.job == .picture ? 200 : 40))
                if !Task.isCancelled && token == self.serial { self.tick() }
            }
        }
    }

    private func tick() {
        let now = time
        let (report, packets) = inbox.pull(at: now)
        measurements.track(report, at: now, inBackground: isBackground)
        if job == .live {
            if receivedGen != report.generation {
                if receivedGen != 0 { clearLine() }
                receivedGen = report.generation
            }
            // Keep genuine soft PCM. Do not start four analyzers on the
            // same all-zero batch that just retired their previous context.
            let recent = report.recentSignal(at: now)
            let enteringSilence = previousSound && !recent
            let oldID = captions.current?.id
            if captions.expireIfNeeded(now: now, enteringSilence: enteringSilence) {
                engine.expireCaption(afterSilence: true)
            }
            previousSound = recent
            engine.pushBatch(packets, digitalSilence: report.zeroSeconds)
            engine.tick(lastSignal: report.lastSignal)
            if oldID != captions.current?.id { refresh() }
            measurements.drops = engine.droppedPackets
            measurements.restarts = engine.overloadRestarts
        }
        if now - refreshAt >= 0.25 {
            if safariLive && running {
                let ready = webCaptions.isRecentlyConnected(at: now)
                if ready != safariConnected { safariConnected = ready }
            }
            if job == .live && runningLanguages != engine.languages { runningLanguages = engine.languages }
            refreshAt = now; samples = measurements; refresh()
            if Int(measurements.elapsed) / 5 != lastDiagnostic {
                lastDiagnostic = Int(measurements.elapsed) / 5
                trace(measurements.summary)
                #if DEBUG
                if job == .live { trace("recognition \(engine.counters)") }
                #endif
            }
        }
    }

    private func clearLine() {
        captions.clear()
        engine.reset()
        refresh()
    }

    func routeChanged(_ note: Notification) {
        guard active, running, job != .picture,
              let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
              [.newDeviceAvailable, .oldDeviceUnavailable, .routeConfigurationChange, .override].contains(reason)
        else { return }
        measurements.routes += 1
        resetStream()
    }

    func resetStream() {
        guard running, job != .picture else { return }
        inbox.reset(); previousSound = false
        clearLine()
        receivedGen = 0
        tick(); refresh()
    }

    func interruption(_ note: Notification) {
        guard active, running || pip else { return }
        if #available(iOS 27, *) {
            guard note.name == AVAudioSession.didBecomeInactiveNotification else { return }
            if let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext,
               context.source == .app { return }
        } else {
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
        }
        stop("音频会话中断，已停止取音。请在通话或其他播放中断结束后重新开始。")
    }

    func scene(_ phase: ScenePhase) {
        if phase == .background { isBackground = true; trace("background pip=\(pip)") }
        if phase == .background, active, !running, !pip, capture == nil {
            stop("请留在随声字幕，等画中画打开并完成共享后再切换 App。")
        }
        if phase == .active {
            isBackground = false
            if safariLive { refresh() }
            if !active { Task { await preflight() } }
        }
    }

    func stop(_ reason: String? = nil) {
        guard active else { return }
        serial += 1
        let token = serial
        job = nil; running = false; pip = false
        setup?.cancel(); setup = nil; ticker?.cancel(); ticker = nil
        capture?.stop(); capture = nil
        inbox.close()
        webCaptions.stop(); safariConnected = false
        engine.stop(); picture.stop()
        detected = nil; runningLanguages = []
        #if DEBUG
        fixture?.stop(); fixture = nil; openingSample = false
        #endif
        captions.clear()
        history = CaptionHistory()
        visible = nil
        notice = reason; state = "已停止"
        measurements.track(inbox.pull().0, at: time, inBackground: isBackground)
        samples = measurements
        UIDevice.current.isBatteryMonitoringEnabled = previousBattery
        trace("stopped cause=\(reason ?? "normal") " + measurements.summary)
        refresh()
        if !isBackground { Task { await preflight() } }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, token == self.serial else { return }
            self.samples.audio.afterStop = self.inbox.pull().0.afterStop
            self.refresh()
            self.trace("afterStop2s=\(self.samples.audio.afterStop)")
        }
    }

    func refresh() {
        var primary: String, secondary: String?
        if job == nil {
            primary = mode == .original ? example : "你带票了吗？"
            secondary = mode == .both ? example : nil
        } else if !running {
            primary = state
        } else if job == .picture {
            state = pip ? "测试画中画" : "正在打开画中画"
            let n = Int(time - began)
            primary = "测试字幕 · \(n) 秒"
            secondary = n / 3 % 2 == 0 ? "仅验证显示，未取音" : "请切换 App、拖动或收起"
        } else {
            let audio = measurements.audio
            let input = audio.status(at: time)
            let hasSound = audio.hasSignal(at: time)
            state = translating ? "正在翻译" : hasSound ? (selection == nil && runningLanguages.count > 1 && detected == nil ? "正在检测语言" : "正在听取") : input
            if job != .live {
                primary = input
                secondary = String(format: "非静音 %.1f 秒 · %.0f dBFS", audio.audible, audio.db)
            } else if let entry = captions.current {
                (primary, secondary) = entry.lines(displayMode)
            } else {
                // Listening state is shown in the app, not across the video.
                primary = ""
            }
        }
        if visible != captions.current { visible = captions.current }
        if foregroundLive { return }
        if safariLive, running {
            webCaptions.show(primary, secondary, scale: scale, captionID: captions.revision,
                             style: style, receivedAt: captions.current?.receivedAt)
            if isBackground { return }
        }
        picture.show(primary: primary, secondary: secondary, scale: scale, style: style, ratio: previewRatio)
    }

    #if DEBUG && targetEnvironment(simulator)
    // UI tests exercise the reading surface without audio, models or a picker.
    func previewTranscript() {
        guard !active else { return }
        destination = .foreground
        mode = .both
        job = .live
        running = true
        let lines = [("Please have your ticket ready.", "请提前准备好车票。"),
                     ("The next stop is the museum.", "下一站是博物馆。"),
                     ("Stay behind the yellow line. The next train is about to arrive.",
                      "请退到黄线以内，下一班列车即将进站。")]
        for i in 0..<24 {
            let pair = lines[i % lines.count]
            let entry = CaptionEntry(.init(text: pair.0, start: Double(i * 4), end: Double(i * 4 + 3)),
                                     language: .english, translation: pair.1, pending: false, now: Double(i * 4))
            history.record(entry)
            captions.receive(entry)
        }
        refresh()
        state = "字幕示例"
    }
    #endif

    #if DEBUG
    // Explicit Xcode smoke test only. No system picker or audio access.
    func pictureCheck() async {
        if CommandLine.arguments.contains("--window-series"), !active {
            try? await Task.sleep(for: .seconds(1))
            guard !active, !Task.isCancelled, !readyLanguages.isEmpty else { return }
            checkingWindow = true
            defer { checkingWindow = false }
            // Use the live preparation path, including speech and translation.
            // No capture source or permission picker may be created in this run.
            for (index, safari) in [false, true, false, false].enumerated() {
                guard !active, !Task.isCancelled else { return }
                destination = safari ? .safari : .pictureInPicture
                trace("windowTest stage=\(index) safari=\(safari)")
                start(.live)
                let token = serial
                for _ in 0..<90 {
                    guard token == serial, !Task.isCancelled else { break }
                    if pip || (safari && !runningLanguages.isEmpty) { break }
                    try? await Task.sleep(for: .milliseconds(200))
                }
                guard serial == token else { return }
                try? await Task.sleep(for: .milliseconds(1400))
                guard serial == token else { return }
                stop()
                let stopped = serial
                try? await Task.sleep(for: .milliseconds(1700))
                guard stopped == serial else { return }
            }
            trace("windowTest finished")
            return
        }
        if CommandLine.arguments.contains("--window-check"), !active {
            destination = .pictureInPicture
            try? await Task.sleep(for: .seconds(1))
            guard !active, !Task.isCancelled else { return }
            start(.picture)
            let token = serial
            for _ in 0..<80 {
                if serial != token || pip { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard serial == token else { return }
            try? await Task.sleep(for: .seconds(3))
            if serial == token { stop() }
            return
        }
        guard CommandLine.arguments.contains("--picture-check"), !active else { return }
        try? await Task.sleep(for: .seconds(1))
        guard !active, !Task.isCancelled else { return }
        start(.picture)
        let token = serial
        for _ in 0..<45 {
            if serial != token || pip { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard serial == token, pip else { return }
        let server = FixtureServer()
        fixture = server
        if let url = try? await server.start(), serial == token {
            let opened = await UIApplication.shared.open(url)
            trace("fixture page requested=\(opened)")
        }
        try? await Task.sleep(for: .seconds(11))
        if serial == token { stop() }
    }

    func openExample(mixed: Bool = false) {
        guard running, !openingSample, job != .picture else { return }
        let token = serial
        openingSample = true
        Task {
            defer { if serial == token { openingSample = false } }
            do {
                let server = fixture ?? FixtureServer()
                fixture = server
                let url = try await server.start(mixed: mixed)
                guard serial == token else { server.stop(); return }
                let opened = await UIApplication.shared.open(url)
                if token == serial {
                    trace("opened local video page=\(opened) mixed=\(mixed)")
                    if !opened { notice = "请检查默认浏览器能否打开本机测试页。" }
                }
            } catch {
                if token == serial { notice = "无法打开本机测试页，请重试。" }
            }
        }
    }
    #endif

    private func trace(_ value: String) {
        #if DEBUG
        print("LIVESTATS \(value)")
        fflush(stdout)
        #endif
    }
}
