import SwiftUI

struct DiagnosticTools: View {
    @ObservedObject var session: LiveSession
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach([LiveTest.picture, .audio, .meter], id: \.rawValue) { kind in
                        Button(kind.rawValue) {
                            dismiss()
                            Task {
                                try? await Task.sleep(for: .milliseconds(420))
                                if !session.active { session.start(kind) }
                            }
                        }.disabled(session.active).frame(minHeight: 44)
                    }
                } header: { Text("分项验证") } footer: {
                    Text("画中画测试仅显示计时文字。其余两项需屏幕共享授权，只统计内部音频，均不识别对白。测试前请结束当前会话。")
                }
                Section("本机语言资源") {
                    ForEach(SourceLanguage.allCases) { language in
                        let status = session.inventory[language]
                        LabeledContent(language.rawValue) {
                            Text("识别\(label(status?.recognition)) · 翻译\(label(status?.translation))")
                        }
                    }
                    #if DEBUG
                    NavigationLink("俄语识别与重复对白自测") { LanguageCheck(fixtures: [.russian]) }.disabled(session.active)
                    NavigationLink("英日韩自动检测自测") { LanguageCheck() }.disabled(session.active)
                    #endif
                    NavigationLink("会话数据") { Diagnostics(session: session, embedded: true) }
                }
                Section {
                    Toggle("先打开画中画", isOn: $session.windowFirst).disabled(session.active)
                } footer: {
                    Text("共享与画中画无法同时开启时，可尝试另一种顺序。关闭此项会先申请共享，等授权界面消失后再开画中画。")
                }
                Section("如何验证") {
                    Text("先单测画中画，再测取音与浮窗。播放有权使用的无保护视频，暂停几秒后继续，检查非静音时长和声音状态是否同步变化。")
                    Text("要验证翻译，请回到首页，选择中文或双语并开始字幕。请勿打开麦克风或其他画中画。")
                    Text("部分视频可能限制录制。收到静音不代表已确定原因。关闭画中画会停止整个会话。")
                }.font(.subheadline)
            }
            .navigationTitle("测试与诊断").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
        }
    }

    private func label(_ ready: Bool?) -> String {
        guard let ready else { return "检查中" }
        return ready ? "已就绪" : "未就绪"
    }
}

struct Diagnostics: View {
    @ObservedObject var session: LiveSession
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    private var r: RunStats { session.samples }
    private var a: AudioReport { r.audio }
    private func seconds(_ number: Double?) -> String {
        number.map { String(format: "%.3f 秒", $0) } ?? "—"
    }
    var body: some View {
        if embedded { content } else {
            NavigationStack { content.toolbar { Button("完成") { dismiss() } } }
        }
    }
    private var content: some View {
        List {
            Section("本次会话") {
                LabeledContent("工作模式", value: r.mode)
                LabeledContent("会话时长", value: seconds(r.elapsed))
                LabeledContent("输出类型", value: r.port)
                LabeledContent("画中画启动耗时", value: seconds(r.pipStart))
                LabeledContent("后台非静音时长", value: seconds(r.samplesBackground))
                LabeledContent("对白语言", value: r.language)
                LabeledContent("识别器", value: r.recognizer)
                LabeledContent("识别准备耗时", value: seconds(r.ready))
                LabeledContent("原文 / 中文更新", value: "\(r.original) / \(r.chinese)")
            }
            Section {
                LabeledContent("格式", value: a.format)
                LabeledContent("电平", value: a.lastPTS == nil ? "—" : String(format: "%.1f dBFS", a.db))
                LabeledContent("首个时间戳", value: seconds(a.firstPTS))
                LabeledContent("末个时间戳", value: seconds(a.lastPTS))
                LabeledContent("有效音频", value: seconds(a.seconds))
                LabeledContent("非静音", value: seconds(a.audible))
                LabeledContent("回调 / 无效", value: "\(a.received) / \(a.invalid)")
                LabeledContent("时间中断或重置", value: "\(a.breaks)")
                LabeledContent("有声转静音", value: "\(r.gapCount)")
                LabeledContent("音频路由变化", value: "\(r.routes)")
                LabeledContent("队列丢包", value: "\(a.dropped + r.drops)")
                LabeledContent("停止后回调", value: session.active ? "—" : "\(a.afterStop)")
            } header: { Text("系统音频") } footer: {
                Text("非静音统计只计高于 −50 dBFS 的音频。更轻的声音也会送入识别。电平无法确认声音来源或判断内容保护。")
            }
            Section("设备状态") {
                LabeledContent("进程内存峰值", value: String(format: "%.1f MiB", r.peakFootprint))
                LabeledContent("最高热状态", value: ["正常","轻微","较热","严重"][min(3,max(0,r.hottest))])
                if let from = r.startCharge, let to = r.charge {
                    LabeledContent("电量", value: String(format: "%.0f%% → %.0f%%", from*100, to*100))
                }
            }
        }.monospacedDigit().navigationTitle("会话数据").navigationBarTitleDisplayMode(.inline)
    }
}
