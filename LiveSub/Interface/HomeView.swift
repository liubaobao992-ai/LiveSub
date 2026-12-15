import SwiftUI
import AVKit
import Translation

struct HomeView: View {
    @StateObject private var session = LiveSession()
    @State private var tools = false
    @State private var audioSetup = false
    @State private var stats = false
    @State private var transcript = false
    @State private var installing = false
    @State private var preparing: SourceLanguage?
    @State private var translation: TranslationSession.Configuration?
    @State private var downloadError: String?
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var widthClass
    private var actionBlue: Color { Color(red: 0.02, green: 0.32, blue: 0.73) }
    private var linkColor: Color { scheme == .dark ? Color(red: 0.42, green: 0.78, blue: 1) : actionBlue }
    private var explanation: Color { .primary.opacity(0.75) }
    private let center = NotificationCenter.default
    private var inactiveNote: Notification.Name {
        if #available(iOS 27, *) { AVAudioSession.didBecomeInactiveNotification }
        else { AVAudioSession.interruptionNotification }
    }
    private var inputName: String { session.language.rawValue }
    private var needsTranslation: Bool { session.mode != .original && session.translationReady == false }
    private var hasSetup: Bool { session.recognitionReady == false || needsTranslation }
    private var mainTitle: String {
        if session.active { return "停止" }
        if !session.recognitionSupported { return "暂无可用识别资源" }
        if session.recognitionReady == false { return "安装\(inputName)识别资源" }
        if needsTranslation {
            return session.offered == nil ? "先用原文字幕" : "准备\(inputName)到简体中文翻译"
        }
        return "开始字幕"
    }

    private var reading: Bool { session.foregroundLive && session.running }

    var body: some View {
        NavigationStack {
            Group {
                if reading { LiveCaptionView(session: session) }
                else { setup }
            }
            .opacity(session.active && phase != .active ? 0 : 1)
            .accessibilityHidden(session.active && phase != .active)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(reading ? session.state : "随声字幕")
            .navigationBarTitleDisplayMode(reading ? .inline : .automatic)
            .toolbar {
                if reading {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { audioSetup = true } label: { Image(systemName: "slider.horizontal.3") }
                            .accessibilityLabel("字幕设置")
                    }
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { tools = true } label: {
                            Image(systemName: "stethoscope").frame(minWidth: 44, minHeight: 44)
                        }.accessibilityLabel("测试与诊断")
                    }
                }
            }
            .sheet(isPresented: $transcript) {
                NavigationStack {
                    TranscriptView(session: session)
                        .toolbar { Button("完成") { transcript = false } }
                }
            }
            .sheet(isPresented: $tools) { DiagnosticTools(session: session) }
            .sheet(isPresented: $stats) { Diagnostics(session: session) }
            .sheet(isPresented: $audioSetup) { CaptionSettingsView(session: session) }
        }
        .tint(linkColor)
        .onOpenURL { url in
            guard url.absoluteString == "livesub-cn://safari", !session.active, !installing else { return }
            // A webpage can open the setup screen only. Sharing still requires
            // the user's explicit in-app action and the system picker.
            session.destination = .safari
            stats = false; tools = false; audioSetup = false
            #if DEBUG
            print("LIVESTATS safariSetup=opened")
            #endif
        }
        .onAppear { session.refresh() }
        .task {
            #if DEBUG
            if CommandLine.arguments.contains("--bridge-check"), !session.active {
                let ok = await checkSignedChannel()
                print("LIVESTATS nativeBridgeSelfCheck=\(ok)")
                fflush(stdout)
            }
            #endif
            await session.preflight()
            #if DEBUG
            #if targetEnvironment(simulator)
            let args = CommandLine.arguments
            if args.contains("--preview-transcript") { session.previewTranscript(); return }
            if args.contains("--preview-japanese") { session.selection = .japanese }
            if args.contains("--preview-russian") { session.selection = .russian }
            if args.contains("--preview-korean") { session.selection = .korean }
            if let i = args.firstIndex(of: "--preview-scale"), i+1 < args.count,
               let percent = Double(args[i+1]), (80...140).contains(percent) {
                session.scale = percent / 100
                audioSetup = true
            }
            #endif
            await session.pictureCheck()
            #endif
        }
        .onChange(of: session.active) { _, active in
            if !active { transcript = false; audioSetup = false }
        }
        .onChange(of: session.selection) { _, _ in downloadError = nil }
        .onChange(of: phase) { _, value in session.scene(value) }
        .onReceive(center.publisher(for: AVAudioSession.routeChangeNotification).receive(on: DispatchQueue.main), perform: session.routeChanged)
        .onReceive(center.publisher(for: inactiveNote).receive(on: DispatchQueue.main), perform: session.interruption)
        .onReceive(center.publisher(for: AVAudioSession.mediaServicesWereResetNotification)) { _ in
            session.stop("系统音频已重启，请重新开始。")
        }
        .onReceive(center.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            session.stop("设备已锁定，字幕已停止。")
        }
        .translationTask(translation) { task in
            do { try await task.prepareTranslation() }
            catch { downloadError = "翻译资源还未就绪。请在系统“翻译”中下载\(preparing?.rawValue ?? inputName)和简体中文。" }
            await session.preflight()
            if session.inventory[preparing ?? session.language]?.translation == true { downloadError = nil }
            preparing = nil
            translation = nil; installing = false
        }
    }

    private var setup: some View {
        GeometryReader { bounds in
            ScrollView {
                Group {
                    if widthClass == .regular && bounds.size.width >= 960 && !typeSize.isAccessibilitySize {
                        HStack(alignment: .top, spacing: 32) {
                            VStack(alignment: .leading, spacing: 22) {
                                preview
                                action
                                privacy
                            }.frame(maxWidth: .infinity)
                            options.frame(maxWidth: .infinity)
                        }.frame(maxWidth: 1080).padding(.top, 14)
                    } else {
                        VStack(alignment: .leading, spacing: 22) {
                            preview
                            action
                            options
                            privacy
                        }.frame(maxWidth: widthClass == .regular ? 610 : 540)
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var privacy: some View {
        Label("只处理本机播放的声音，麦克风关闭。记录仅在本次会话保留，停止或锁屏后清空。复制内容仅限本机，5 分钟后过期。", systemImage: "lock.shield")
            .font(.footnote).foregroundStyle(explanation).fixedSize(horizontal: false, vertical: true)
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(session.state, systemImage: session.running ? "waveform" : "circle.dashed")
                    .foregroundStyle(session.running ? linkColor : explanation)
                Spacer()
                Text(session.safariLive ? (session.safariConnected ? "Safari 已连接" : "等候 Safari") : session.active ? (session.pip ? "画中画已开启" : session.job?.rawValue ?? "") : "字幕预览")
                    .foregroundStyle(explanation)
            }.font(.subheadline.weight(.medium))
            PictureView(picture: session.picture)
                .aspectRatio(session.previewRatio.aspect, contentMode: .fit).frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .accessibilityHint(session.active ? "当前字幕" : "仅为示例，尚未开始取音")
            if let detail = session.detail {
                Label(detail, systemImage: "info.circle").fixedSize(horizontal: false, vertical: true)
            } else {
                Text(helper).foregroundStyle(explanation).fixedSize(horizontal: false, vertical: true)
            }
        }.font(.subheadline)
    }

    private var helper: String {
        if session.job == .picture { return "计时字幕仅测试画中画。可以切换 App、拖动或向屏幕边缘收起。" }
        if session.job == .audio { return "此测试只统计内部音频。请切换到播放器，播放后暂停，再回来看结果。" }
        if session.safariLive && session.running {
            return session.safariConnected
                ? "网页已连接。请在网页内播放有声视频，结束时回到这里点“停止”。"
                : "回到 Safari 的视频页，点地址栏旁的页面菜单 → 随声字幕。已点过且页面显示等待时，直接播放视频。"
        }
        if session.running {
            if session.pip { return "切到视频 App 播放有声视频。可把画中画拖到上方，或滑向屏幕边缘收起。" }
            return "请保留当前页面，等待系统打开画中画。"
        }
        if session.active { return "请在系统提示中共享整个屏幕。取消共享即可停止。" }
        if !session.recognitionSupported { return "本机暂不支持\(inputName)离线识别。请选择其他对白语言。" }
        if session.recognitionReady == false { return "需要本机\(inputName)识别资源。安装完成后就能开始识别。" }
        if needsTranslation {
            if session.offered == nil { return "本机暂不支持\(inputName)直译简体中文，可以先看原文字幕。" }
            return "需要\(inputName)和简体中文离线资源。请在系统提示中确认准备。"
        }
        if session.destination == .foreground { return "按提示共享整个屏幕，留在前台或分屏播放视频。可随时回看本次会话的完整对白。" }
        if session.destination == .safari { return "点“开始字幕”并共享整个屏幕。回到 Safari，在视频页的页面菜单点“随声字幕”。" }
        return session.windowFirst ? "开始后会先打开画中画。按提示共享整个屏幕，再切换到视频 App。" : "按提示共享整个屏幕。等画中画出现，再切换到视频 App。"
    }

    private var action: some View {
        VStack(alignment: .leading, spacing: 10) {
            if installing { ProgressView("正在准备语言资源…") }
            if let downloadError { Text(downloadError).font(.footnote) }
            Button {
                if session.active { session.stop() }
                else if session.recognitionReady == false { installRecognition() }
                else if needsTranslation && session.offered == nil { session.mode = .original; session.start() }
                else if needsTranslation { installTranslation() }
                else { session.start() }
            } label: {
                Label(mainTitle, systemImage: session.active ? "stop.fill" : hasSetup ? "arrow.down.circle" : "captions.bubble")
                    .foregroundStyle(.white).font(.headline).frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .tint(session.active ? Color(red: 0.72, green: 0.09, blue: 0.12) : actionBlue)
            .disabled(!session.active && (!session.recognitionSupported || installing || session.recognitionReady == nil || session.translationReady == nil))
            .accessibilityIdentifier("session.action")
            if !session.active && needsTranslation && session.offered != nil && session.recognitionReady == true {
                Button("先用原文字幕") {
                    session.mode = .original; session.start()
                }.frame(maxWidth: .infinity, minHeight: 44)
            }
            #if DEBUG
            if (session.selection == nil || session.language == .english) && session.running && (session.pip || session.safariLive || session.job == .audio) && session.job != .picture {
                if session.selection == nil && [SourceLanguage.english, .japanese, .korean].allSatisfy(session.runningLanguages.contains) {
                    Button { session.openExample(mixed: true) } label: {
                        Label("在浏览器播放英日韩样片", systemImage: "globe.asia.australia").frame(maxWidth: .infinity, minHeight: 44)
                    }.disabled(session.openingSample)
                }
                Button { session.openExample() } label: {
                    Label("在浏览器播放 20 句样片", systemImage: "safari").frame(maxWidth: .infinity, minHeight: 44)
                }.disabled(session.openingSample)
            }
            #endif
            if session.running && session.job == .live {
                Button("查看翻译记录") { transcript = true }.frame(minHeight: 44)
            }
            if session.running && session.job != .picture {
                HStack {
                    Button("清空当前字幕") { session.resetStream() }.frame(minHeight: 44)
                    Spacer()
                    Button("查看取音数据") { stats = true }.frame(minHeight: 44)
                }.font(.subheadline)
            }
        }.disabled(installing && !session.active)
    }

    private func installTranslation(_ language: SourceLanguage? = nil) {
        let target = language ?? session.language
        preparing = target
        installing = true; downloadError = nil
        let source = target.locale.language, zh = Locale.Language(identifier: "zh-Hans")
        if #available(iOS 26.4, *) {
            translation = TranslationSession.Configuration(source: source, target: zh, preferredStrategy: session.inventory[target]?.offered == .highFidelity ? .highFidelity : .lowLatency)
        } else { translation = TranslationSession.Configuration(source: source, target: zh) }
    }

    private func installRecognition(_ language: SourceLanguage? = nil) {
        let target = language ?? session.language
        installing = true; downloadError = nil
        Task {
            do { try await LanguageEngine.install(target) }
            catch { downloadError = "\(target.rawValue)识别资源安装未完成。请检查网络或稍后重试。" }
            await session.preflight()
            installing = false
        }
    }

    @ViewBuilder private var languageStatus: some View {
        let usable = session.active ? session.runningLanguages : session.readyLanguages
        let listed = usable.map(\.rawValue).joined(separator: "、")
        Group {
            if session.inventory.isEmpty { Text("检查本机语言资源…") }
            else if let active = session.detected, session.active {
                Text(usable.count > 1 ? "正在检测\(listed) · 当前为\(active.rawValue)" : "当前仅\(active.rawValue)可用")
            } else if usable.isEmpty { Text("请先准备离线语言资源。") }
            else if usable.count == 1 { Text("当前仅\(listed)可用。准备更多语言后即可自动切换。") }
            else { Text("自动检测\(listed)。视频只用一种语言时，选定该语言可减少误判。") }
        }.foregroundStyle(explanation).font(.footnote).fixedSize(horizontal: false, vertical: true)
        if !session.active {
            ForEach(SourceLanguage.allCases) { language in
                if let item = session.inventory[language], !usable.contains(language),
                   !(usable.isEmpty && language == session.language) {
                    if !item.supported || (item.recognition && item.offered == nil && session.mode != .original) {
                        Text("\(language.rawValue)暂不可用").font(.footnote).foregroundStyle(explanation)
                    } else {
                        Button {
                            if item.recognition { installTranslation(language) }
                            else { installRecognition(language) }
                        } label: {
                            Label(item.recognition ? "准备\(language.rawValue)到简体中文翻译" : "安装\(language.rawValue)识别资源",
                                  systemImage: "arrow.down.circle").font(.subheadline).frame(minHeight: 44)
                        }.disabled(installing)
                    }
                }
            }
        }
    }

    private var languagePicker: some View {
        Picker("对白语言", selection: $session.selection) {
            Text("自动").tag(nil as SourceLanguage?)
            ForEach(SourceLanguage.allCases) { language in Text(language.rawValue).tag(Optional(language)) }
        }
    }

    private var destinationHint: String {
        switch session.destination {
        case .foreground: "在前台或分屏中阅读完整对白和翻译记录，不开启画中画。"
        case .safari: "页面菜单里找不到“随声字幕”？点“管理扩展”启用它，并允许访问当前网站。请在网页内播放。"
        case .pictureInPicture: "适合在其他 App 内观看视频。透明或半透明画面可能显示黑底。"
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent {
                    Text(session.mode == .original ? "原文" : "译为简体中文").foregroundStyle(explanation)
                } label: { Label("对白语言", systemImage: "character.bubble") }
                Group {
                    if typeSize.isAccessibilitySize {
                        languagePicker.pickerStyle(.menu)
                    } else {
                        languagePicker.pickerStyle(.segmented)
                    }
                }
                .frame(minHeight: 44)
                .disabled(session.active || installing).accessibilityIdentifier("source.language")
                if session.selection == nil { languageStatus }
                else if session.active { Text("停止后可切换对白语言。").font(.footnote).foregroundStyle(explanation) }
            }.padding(.vertical, 12)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Label("字幕位置", systemImage: "rectangle.on.rectangle")
                let destinations = Picker("字幕位置", selection: $session.destination) {
                    ForEach(CaptionDestination.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Group {
                    if typeSize.isAccessibilitySize { destinations.pickerStyle(.menu) }
                    else { destinations.pickerStyle(.segmented) }
                }.disabled(session.active).frame(minHeight: 44)
                Text(destinationHint)
                    .font(.footnote).foregroundStyle(explanation).fixedSize(horizontal: false, vertical: true)
            }.padding(.vertical, 12)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Label("显示模式", systemImage: "captions.bubble")
                Picker("显示模式", selection: $session.mode) {
                    ForEach(CaptionMode.allCases) { option in Text(option.title).tag(option) }
                }.pickerStyle(.segmented).frame(minHeight: 44)
            }.padding(.vertical, 12)
            Divider()
            Button { audioSetup = true } label: {
                HStack {
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            Label("字幕外观", systemImage: "textformat.size")
                            Spacer(minLength: 12)
                            Text(session.style.title).foregroundStyle(explanation)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Label("字幕外观", systemImage: "textformat.size")
                            Text(session.style.title).font(.subheadline).foregroundStyle(explanation)
                        }.padding(.vertical, 10)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }.contentShape(Rectangle()).frame(minHeight: 54)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
        .labelStyle(SettingLabel())
    }
}

struct SettingLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 10) {
            configuration.icon.foregroundStyle(Color.accentColor).frame(width: 24)
            configuration.title
        }
    }
}
