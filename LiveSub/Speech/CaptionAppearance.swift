import Foundation

// Raw values are stable wire and preference identifiers, independent of UI copy.
enum CaptionStyle: String, CaseIterable {
    case outline, translucent, gray, dark, light
    static let standard: Self = .outline
    var outlined: Bool { self == .gray || self == .outline }
    var title: String {
        switch self {
        case .outline: "透明 · 黑边白字"
        case .translucent: "半透明深灰 · 白字"
        case .gray: "浅灰底 · 黑边白字"
        case .dark: "深色底 · 白字"
        case .light: "浅色底 · 黑字"
        }
    }
}

enum CaptionRatio: String, CaseIterable {
    case compact, standard, multiline
    var height: Int {
        switch self {
        case .compact: 240
        case .standard: 320
        case .multiline: 400
        }
    }
    var aspect: CGFloat { 960 / CGFloat(height) }
    var title: String {
        switch self {
        case .compact: "紧凑宽条 4:1（推荐）"
        case .standard: "标准 3:1"
        case .multiline: "多行大框 2.4:1"
        }
    }
}
