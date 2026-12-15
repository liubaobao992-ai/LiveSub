import Foundation

enum CaptionDestination: String, CaseIterable {
    case foreground, pictureInPicture, safari
    var title: String {
        switch self {
        case .foreground: "前台大字幕"
        case .pictureInPicture: "系统画中画"
        case .safari: "Safari 透明字幕"
        }
    }
}

enum CaptionMode: String, CaseIterable, Identifiable {
    case chinese, both, original
    var id: Self { self }
    var title: String {
        switch self {
        case .chinese: "中文"
        case .both: "双语"
        case .original: "原文"
        }
    }
}

// Keep the persistence surface typed. No entry, transcript or untyped text setter.
struct CaptionPreferences {
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var language: SourceLanguage? {
        get { SourceLanguage.allCases.first { $0.locale.identifier == defaults.string(forKey: "caption.language") } }
        nonmutating set { defaults.set(newValue?.locale.identifier ?? "auto", forKey: "caption.language") }
    }
    var destination: CaptionDestination {
        get { CaptionDestination(rawValue: defaults.string(forKey: "caption.destination") ?? "") ?? .safari }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "caption.destination") }
    }
    var mode: CaptionMode {
        get { CaptionMode(rawValue: defaults.string(forKey: "caption.mode") ?? "") ?? .both }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "caption.mode") }
    }
    var scale: Double {
        get {
            let value = defaults.double(forKey: "caption.scale")
            return (0.8...1.4).contains(value) ? value : 1
        }
        nonmutating set { defaults.set(newValue, forKey: "caption.scale") }
    }
    var style: CaptionStyle {
        get { CaptionStyle(rawValue: defaults.string(forKey: "caption.style") ?? "") ?? .standard }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "caption.style") }
    }
    var windowFirst: Bool {
        get { defaults.object(forKey: "caption.windowFirst") as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: "caption.windowFirst") }
    }
    var ratio: CaptionRatio {
        get { CaptionRatio(rawValue: defaults.string(forKey: "caption.ratio") ?? "") ?? .compact }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "caption.ratio") }
    }
}
