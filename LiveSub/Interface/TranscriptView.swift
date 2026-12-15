import SwiftUI
import UniformTypeIdentifiers

struct TranscriptView: View {
    @ObservedObject var session: LiveSession
    @Environment(\.scenePhase) private var phase
    @State private var following = true
    @State private var browsing = false
    @State private var copied = false

    private func copy(_ text: String) {
        guard phase == .active, session.running, !text.isEmpty else { return }
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
        copied = true
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("翻译记录").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { copy(session.history.copyText) } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 44, height: 44)
                }.accessibilityLabel("复制全部")
                Button(role: .destructive) { session.clearHistory() } label: {
                    Image(systemName: "trash").frame(width: 44, height: 44)
                }.accessibilityLabel("清空记录").accessibilityIdentifier("history.clear")
            }
            .disabled(session.history.entries.isEmpty)
            .padding(.leading, 20).padding(.trailing, 8).padding(.vertical, 4)
            Divider()
            if session.history.entries.isEmpty {
                Text("本次会话的对白会显示在这里。停止或锁屏后自动清空。")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .accessibilityIdentifier("history.empty")
            } else {
                transcript
            }
        }
        .background(Color(uiColor: .systemBackground))
        .privacySensitive()
        .opacity(phase == .active ? 1 : 0)
        .accessibilityHidden(phase != .active)
        .onChange(of: session.history.entries.isEmpty) { _, empty in
            if empty { following = true; browsing = false }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { copied = false }
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(session.history.entries) { entry in
                        HStack(alignment: .top, spacing: 4) {
                            VStack(alignment: .leading, spacing: 6) {
                                if let text = entry.chinese {
                                    Text(text).font(.body.weight(.medium))
                                }
                                Text(entry.original)
                                    .font(entry.chinese == nil ? .body : .subheadline)
                                    .foregroundStyle(entry.chinese == nil ? Color.primary : Color.secondary)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 16)
                            Button { copy(entry.copyText) } label: {
                                Image(systemName: "doc.on.doc").font(.subheadline).frame(width: 44, height: 44)
                            }.accessibilityLabel("复制这条记录")
                        }
                        Divider()
                    }
                    Color.clear.frame(height: 8).id("latest")
                }.padding(.leading, 20).padding(.trailing, 8)
            }
            .accessibilityIdentifier("history.scroll")
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onScrollPhaseChange { _, next, context in
                if next == .interacting { browsing = true; following = false }
                if next == .idle && browsing {
                    browsing = false
                    let g = context.geometry
                    following = g.contentSize.height - g.visibleRect.maxY < 24
                }
            }
            .onChange(of: session.history.version, initial: true) { _, _ in
                if following { proxy.scrollTo("latest", anchor: .bottom) }
            }
            .overlay(alignment: .bottom) {
                if !following {
                    Button {
                        browsing = false
                        following = true
                        proxy.scrollTo("latest", anchor: .bottom)
                    } label: {
                        Label("回到最新", systemImage: "arrow.down").frame(minHeight: 32)
                    }
                    .buttonStyle(.borderedProminent).padding(.bottom, 10)
                    .accessibilityIdentifier("history.latest")
                }
            }
        }
    }
}
