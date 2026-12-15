import SwiftUI

struct CaptionSettingsView: View {
    @ObservedObject var session: LiveSession
    @Environment(\.dismiss) private var dismiss
    @State private var preview = CaptionPicture()

    var body: some View {
        NavigationStack {
            Form {
                Section("样式示例") {
                    PictureView(picture: preview)
                        .aspectRatio(session.previewRatio.aspect, contentMode: .fit)
                        .onChange(of: session.scale, initial: true) { _, _ in draw() }
                        .onChange(of: session.style) { _, _ in draw() }
                        .onChange(of: session.mode) { _, _ in draw() }
                        .onChange(of: session.previewRatio) { _, _ in draw() }
                        .onChange(of: session.example) { _, _ in draw() }
                        .listRowInsets(EdgeInsets())
                }
                Section {
                    Picker("显示模式", selection: $session.mode) {
                        ForEach(CaptionMode.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("字幕样式", selection: $session.style) {
                        ForEach(CaptionStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    let percent = "\(Int((session.scale * 100).rounded()))%"
                    LabeledContent("字幕大小", value: percent)
                    Slider(value: $session.scale, in: 0.8...1.4, step: 0.1) { Text("字幕大小") }
                        .accessibilityValue(percent)
                } footer: {
                    Text("系统画中画可能给透明或半透明像素垫上黑底。需要真正透明时，请选择 Safari 透明字幕，在网页内播放。")
                }
                if session.destination == .pictureInPicture {
                    Section {
                        Picker("画中画比例", selection: $session.ratio) {
                            ForEach(CaptionRatio.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.disabled(session.active)
                    } footer: {
                        Text("开始前可调整比例。播放时可双指缩放画中画，超长句可在翻译记录中查看全文。")
                    }
                }
                if session.foregroundLive {
                    Section {
                        LabeledContent("对白语言", value: session.detected?.rawValue ?? session.selection?.rawValue ?? "自动")
                        NavigationLink("查看取音数据") { Diagnostics(session: session, embedded: true) }
                        Button("清空当前字幕") { session.resetStream() }
                        if let detail = session.detail { Text(detail) }
                    }
                }
            }
            .navigationTitle(session.foregroundLive ? "字幕设置" : "字幕外观")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
        }
    }

    private func draw() {
        preview.show(primary: session.mode == .original ? session.example : "你带票了吗？",
                     secondary: session.mode == .both ? session.example : nil,
                     scale: session.scale, style: session.style, ratio: session.previewRatio)
    }
}
