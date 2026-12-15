import SwiftUI
import AVKit

struct PictureView: UIViewRepresentable {
    let picture: CaptionPicture
    func makeUIView(context: Context) -> UIView { picture.view }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

@main struct LiveSubApp: App {
    #if DEBUG
    private static let tests: [LanguageCheck.Fixture] = {
        let args = CommandLine.arguments
        var result: [LanguageCheck.Fixture] = []
        if args.contains("--russian-check") { result.append(.russian) }
        if args.contains("--mixed-check") { result.append(.mixed) }
        if args.contains("--english-check") { result.append(.dialogue) }
        return result
    }()
    @State private var checking = !LiveSubApp.tests.isEmpty
    #endif
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if CommandLine.arguments.contains("--offline-check") {
                OfflineCheck()
            } else if checking {
                LanguageCheck(fixtures: Self.tests) { checking = false }
            } else {
                HomeView()
            }
            #else
            HomeView()
            #endif
        }
    }
}
