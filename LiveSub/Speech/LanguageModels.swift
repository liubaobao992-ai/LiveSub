import Foundation
import Speech
import Translation

enum SourceLanguage: String, CaseIterable, Identifiable, Sendable {
    case english = "英语"
    case japanese = "日语"
    case korean = "韩语"
    case russian = "俄语"

    var id: Self { self }
    var locale: Locale {
        switch self {
        case .english: Locale(identifier: "en-US")
        case .japanese: Locale(identifier: "ja-JP")
        case .korean: Locale(identifier: "ko-KR")
        case .russian: Locale(identifier: "ru-RU")
        }
    }
}

enum LanguageFailure: LocalizedError {
    case unsupported, missing, preparing, audioFormat, analysis

    var errorDescription: String? {
        switch self {
        case .unsupported: "这台设备暂不支持所选语言的离线识别。"
        case .missing: "请先安装所选语言的离线识别资源。"
        case .preparing: "语音识别资源正在安装，请稍后再试。"
        case .audioFormat: "当前音频格式无法用于语音识别。"
        case .analysis: "设备端语音识别已中断，请重新开始。"
        }
    }
}

enum RecognitionModel {
    case speech(Locale), dictation(Locale)

    var module: any SpeechModule { makeModule(scored: false) }
    func makeModule(scored: Bool) -> any SpeechModule {
        switch self {
        case .speech(let locale):
            return SpeechTranscriber(locale: locale, transcriptionOptions: [],
                              reportingOptions: [.volatileResults, .fastResults], attributeOptions: scored ? [.transcriptionConfidence] : [])
        case .dictation(let locale):
            var config = DictationTranscriber.Preset.progressiveLongDictation
            if scored { config.attributeOptions.insert(.transcriptionConfidence) }
            return DictationTranscriber(locale: locale, preset: config)
        }
    }

    static func supported(_ language: SourceLanguage = .english) async -> [RecognitionModel] {
        let requested = language.locale
        var models = [RecognitionModel]()
        if SpeechTranscriber.isAvailable,
           let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested),
           locale.language.languageCode == requested.language.languageCode {
            models.append(.speech(locale))
        }
        if let locale = await DictationTranscriber.supportedLocale(equivalentTo: requested),
           locale.language.languageCode == requested.language.languageCode {
            models.append(.dictation(locale))
        }
        return models
    }

    // A model can already be installed system-wide even before this application
    // has its own AssetInventory reservation. prepareToAnalyze is the final check.
    func hasLocalAssets() async -> Bool {
        let status = await AssetInventory.status(forModules: [module])
        if status == .installed { return true }
        guard status == .supported else { return false }
        switch self {
        case .speech(let locale): return await SpeechTranscriber.installedLocales.contains(locale)
        case .dictation(let locale): return await DictationTranscriber.installedLocales.contains(locale)
        }
    }

    static func install(_ language: SourceLanguage) async throws {
        guard let model = await supported(language).first else { throw LanguageFailure.unsupported }
        let modules = [model.module]
        guard await AssetInventory.status(forModules: modules) != .downloading else {
            throw LanguageFailure.preparing
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
            try Task.checkCancellation()
            try await request.downloadAndInstall()
        }
    }
}

enum ChineseModel: String {
    case lowLatency, highFidelity

    private static let target = Locale.Language(identifier: "zh-Hans")

    @available(iOS 26.4, macOS 26.4, *)
    var strategy: TranslationSession.Strategy {
        self == .lowLatency ? .lowLatency : .highFidelity
    }

    func installedSession(_ language: SourceLanguage) -> TranslationSession {
        let source = language.locale.language
        if #available(iOS 26.4, macOS 26.4, *) {
            return TranslationSession(installedSource: source, target: Self.target, preferredStrategy: strategy)
        }
        return TranslationSession(installedSource: source, target: Self.target)
    }

    private func supports(_ language: SourceLanguage) async -> Bool {
        let availability: LanguageAvailability
        if #available(iOS 26.4, macOS 26.4, *) {
            availability = LanguageAvailability(preferredStrategy: strategy)
        } else {
            guard self == .lowLatency else { return false }
            availability = LanguageAvailability()
        }
        return await availability.status(from: language.locale.language, to: Self.target) != .unsupported
    }

    /// For a user-initiated preparation prompt. Support does not imply installation.
    static func offered(_ language: SourceLanguage) async -> ChineseModel? {
        for model in [ChineseModel.lowLatency, .highFidelity] where await model.supports(language) {
            return model
        }
        return nil
    }

    static func check(_ language: SourceLanguage = .english) async -> (model: ChineseModel?, issue: String?) {
        var supported = false
        for model in [ChineseModel.lowLatency, .highFidelity] where await model.supports(language) {
            supported = true
            let session = model.installedSession(language)
            defer { session.cancel() }
            // No .translationTask or prepareTranslation here. Only sessions with
            // existing local assets can be selected, even for Apple Intelligence.
            if !session.canRequestDownloads, await session.isReady { return (model, nil) }
        }
        return (nil, supported
            ? "仅显示原文。请在系统“翻译”中下载\(language.rawValue)和简体中文，再重新开始。"
            : "此设备暂不支持从\(language.rawValue)直接翻译到简体中文，仅显示原文。")
    }
}
