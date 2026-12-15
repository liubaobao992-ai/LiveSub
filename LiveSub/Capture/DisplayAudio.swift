import Foundation
import CoreMedia


@MainActor protocol CaptureSession: AnyObject {
    func present()
    func stop()
}

#if canImport(ScreenCaptureKit) && !targetEnvironment(simulator)
import ScreenCaptureKit

@available(iOS 27.0, *)
@MainActor final class DisplayAudio: NSObject, CaptureSession, SCContentSharingPickerObserver, SCStreamDelegate, SCStreamOutput {
    private let picker = SCContentSharingPicker.shared
    private var stream: SCStream?
    private var waiting = false
    private var closed = false
    private let events: (String?) -> Void
    nonisolated let inbox: AudioInbox
    private let audio = DispatchQueue(label: "LiveSub.pcm", qos: .userInitiated)
    private let discard = DispatchQueue(label: "LiveSub.discard", qos: .utility)

    init(_ inbox: AudioInbox, events: @escaping (String?) -> Void) {
        self.inbox = inbox; self.events = events
    }

    func present() {
        guard !closed, !waiting, stream == nil else { return }
        guard picker.isAvailable else { events("系统暂不允许屏幕采集。请检查屏幕使用时间限制及其他录屏会话。"); return }
        var config = SCContentSharingPickerConfiguration()
        config.showsMicrophoneControl = false
        config.showsCameraControl = false
        picker.defaultConfiguration = config
        picker.add(self)
        picker.isActive = true
        waiting = true
        picker.present()
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor [weak self] in
            guard let self, !self.closed else { return }
            guard self.waiting else {
                if stream === self.stream { self.events("共享来源发生变化。请重新开始字幕。") }
                return
            }
            self.waiting = false
            await self.start(filter)
        }
    }

    private func start(_ filter: SCContentFilter) async {
        guard !filter.isMicrophoneEnabled, !filter.isCameraEnabled else {
            events("麦克风或摄像头已开启，已取消采集。"); return
        }
        guard filter.style != .window else { events("请共享整个屏幕，单个窗口无法取到其他 App 的声音。"); return }
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48000
        configuration.channelCount = 2
        // iOS does not support minimumFrameInterval. Keep the unused display
        // stream small. It never leaves the callback below.
        configuration.width = 160; configuration.height = 160
        let next = SCStream(filter: filter, configuration: configuration, delegate: self)
        stream = next
        do {
            try next.addStreamOutput(self, type: .audio, sampleHandlerQueue: audio)
            try next.addStreamOutput(self, type: .screen, sampleHandlerQueue: discard)
            inbox.open()
            try await next.startCapture()
            guard !closed else { try? await next.stopCapture(); return }
            events(nil)
        } catch {
            if !closed { events(Self.failure(error)) }
        }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        inbox.receive(sampleBuffer)
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, !self.closed else { return }
            self.events(Self.failure(error))
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor [weak self] in self?.abort("已取消屏幕共享。") }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor [weak self] in self?.abort(Self.failure(error)) }
    }

    private func abort(_ text: String) {
        if !closed { events(text) }
    }

    private static func failure(_ error: Error) -> String {
        switch (error as NSError).code {
        case -3801: return "未获屏幕共享权限。请重新开始并允许共享整个屏幕。"
        case -3817: return "已从系统停止屏幕共享。"
        case -3824: return "系统拒绝后台采集，请检查 screen-capture 后台模式。"
        case -3818: return "系统无法启动音频采集。请先结束其他录屏。"
        case -3821: return "系统停止了共享，请重新开始。"
        default: return "屏幕共享不可用（\((error as NSError).code)）。请结束其他录屏后重试。"
        }
    }

    func stop() {
        guard !closed else { return }
        closed = true; waiting = false; inbox.close()
        picker.remove(self); picker.isActive = false
        if let old = stream {
            stream = nil
            old.stopCapture { _ in }
        }
    }
}
#endif
