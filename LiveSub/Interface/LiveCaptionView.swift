import SwiftUI

struct LiveCaptionView: View {
    @ObservedObject var session: LiveSession
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .largeTitle) private var baseSize: CGFloat = 36

    var body: some View {
        GeometryReader { bounds in
            if bounds.size.width >= 960 {
                VStack(spacing: 0) {
                    controls
                    Divider()
                    HStack(spacing: 0) {
                        live.frame(width: floor(bounds.size.width * 0.64))
                        Divider()
                        TranscriptView(session: session)
                    }
                }
            } else {
                VStack(spacing: 0) {
                    live.frame(height: bounds.size.height * 0.47)
                    Divider()
                    TranscriptView(session: session)
                    Divider()
                    controls
                }
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 16) {
            let modes = Picker("显示模式", selection: $session.mode) {
                ForEach(CaptionMode.allCases) { Text($0.title).tag($0) }
            }
            if typeSize.isAccessibilitySize {
                modes.pickerStyle(.menu)
            } else {
                modes.pickerStyle(.segmented).frame(maxWidth: 360)
            }
            Spacer(minLength: 0)
            Button { session.stop() } label: {
                Label("停止", systemImage: "stop.fill").frame(minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.72, green: 0.09, blue: 0.12))
            .accessibilityIdentifier("session.action")
        }.padding(.horizontal, 18).padding(.vertical, 8)
    }

    private var live: some View {
        GeometryReader { bounds in
            let lines = session.visible?.lines(session.displayMode) ?? ("", nil)
            let size = baseSize * min(1.65, max(0.85, bounds.size.width / 470)) * session.scale
            ScrollView {
                VStack(spacing: 16) {
                    if lines.0.isEmpty {
                        Text(session.state).font(.title3.weight(.medium))
                    } else {
                        Text(lines.0).font(.system(size: size, weight: .semibold))
                            .accessibilityIdentifier("live.primary")
                        if let source = lines.1 {
                            Text(source).font(.system(size: size * 0.65, weight: .medium))
                                .accessibilityIdentifier("live.secondary")
                        }
                    }
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(session.style == .light ? Color.black : Color.white)
                .modifier(CaptionOutline(enabled: session.style.outlined))
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: bounds.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(session.visible?.id)
            .background(Color(uiColor: session.style.background))
            .background(session.style == .translucent ? Color.black : Color.clear)
        }
        .privacySensitive()
    }
}

private struct CaptionOutline: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content
                .shadow(color: .black, radius: 0, x: 1.5, y: 0)
                .shadow(color: .black, radius: 0, x: -1.5, y: 0)
                .shadow(color: .black, radius: 0, x: 0, y: 1.5)
                .shadow(color: .black, radius: 0, x: 0, y: -1.5)
        } else { content }
    }
}
