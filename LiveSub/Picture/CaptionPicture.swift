import AVKit
import UIKit

private final class CaptionSurface: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

/// A reused display layer can report ready immediately after a flush while
/// AVKit is still attaching the new controller. Require four consecutive
/// observations at 100 ms intervals. Each controller gets just one request.
struct PictureStartGate {
    private var consecutive = 0
    private(set) var requested = false

    mutating func shouldStart(ready: Bool) -> Bool {
        guard !requested else { return false }
        consecutive = ready ? consecutive + 1 : 0
        guard consecutive >= 4 else { return false }
        requested = true
        return true
    }
}

/// Foreground preview and system picture-in-picture share one live video source.
/// No audio samples are produced. A successful start is reported only by AVKit.
@MainActor
final class CaptionPicture: NSObject {
    private let surface = CaptionSurface()
    var view: UIView { surface }
    var onState: ((Bool, String?) -> Void)?

    private var player: AVPictureInPictureController?
    private var monitor: Task<Void, Never>?
    private var sessionActive = false
    private var current: CaptionFrame?
    private var resize: Task<Void, Never>?
    private var renderWidth: CGFloat = 0
    private var image: CVPixelBuffer?
    private lazy var output = captionOutput(for: surface.displayLayer)
    private var clearing = false

    private func report(_ event: String, _ controller: AVPictureInPictureController) {
        #if DEBUG
        let window = surface.window
        let rect = surface.convert(surface.bounds, to: window)
        let visible = window.map { $0.bounds.intersection(rect) } ?? .zero
        let layer = surface.displayLayer
        let now = ProcessInfo.processInfo.systemUptime
        print("LSPIP \(event) t=\(String(format: "%.3f",now)) active=\(controller.isPictureInPictureActive) suspended=\(controller.isPictureInPictureSuspended) possible=\(controller.isPictureInPicturePossible) ready=\(layer.isReadyForDisplay) scene=\(window?.windowScene?.activationState.rawValue ?? -2) visible=\(Int(visible.width))x\(Int(visible.height)) hidden=\(surface.isHidden)")
        fflush(stdout)
        #endif
    }

    override init() {
        super.init()
        surface.isOpaque = false
        surface.backgroundColor = .clear
        surface.displayLayer.isOpaque = false
        surface.displayLayer.backgroundColor = UIColor.clear.cgColor
        surface.isAccessibilityElement = true
        surface.accessibilityTraits = [.staticText, .updatesFrequently]
        surface.displayLayer.videoGravity = .resizeAspect
    }

    func show(primary: String, secondary: String?, scale: Double, style: CaptionStyle,
              ratio: CaptionRatio = .compact) {
        let fixed = player == nil ? ratio : current?.ratio ?? ratio
        let frame = CaptionFrame(primary: primary, secondary: secondary, scale: scale, style: style,
                                 ratio: fixed, renderWidth: renderWidth)
        guard current != frame || !surface.displayLayer.isReadyForDisplay else { return }
        current = frame
        surface.accessibilityLabel = [frame.primary, frame.secondary].compactMap { $0 }.joined(separator: "。")
        image = frame.pixels()
        if !enqueue(), player != nil { finish(error: "字幕画面生成失败，请重新开始。") }
    }

    @discardableResult
    private func enqueue() -> Bool {
        guard let image else { return false }
        guard !clearing else { return true } // clear() submits the newest frame when done.
        guard (try? output.enqueue(image)) == true else { return false }
        surface.isHidden = false
        return true
    }

    func start() {
        guard player == nil else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            finish(error: "此设备无法启动系统画中画。")
            return
        }
        if image == nil { show(primary: "等待音频", secondary: nil, scale: 1, style: .standard) }
        guard UIApplication.shared.applicationState == .active else {
            finish(error: "请在随声字幕前台打开画中画。")
            return
        }
        let session = AVAudioSession.sharedInstance()
        var phase = "配置"
        do {
            // AVKit needs the playback session. Do not request recording, change the route,
            // duck other players, replay captured content, or synthesize silent audio.
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            phase = "激活"
            try session.setActive(true)
            sessionActive = true
        } catch {
            let reason = error as NSError
            #if DEBUG
            print("LIVESTATS playback=\(phase) domain=\(reason.domain) code=\(reason.code)")
            #endif
            finish(error: "无法\(phase)混音会话（\(reason.code)）。请保持本页打开，稍后重试。")
            return
        }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: surface.displayLayer, playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        player = controller
        guard enqueue() else {
            finish(error: "无法送出字幕画面，请重新开始。")
            return
        }
        controller.invalidatePlaybackState()
        // isPictureInPicturePossible is asynchronous. A bounded wait also covers the first
        // SwiftUI layout pass. A missing callback must not leave a hidden capture running.
        monitor = Task { [weak self, weak controller] in
            var gate = PictureStartGate()
            for tick in 0..<80 {
                guard !Task.isCancelled, let self, let controller, self.player === controller else { return }
                if tick % 10 == 0 { self.report("tick-\(tick)", controller) }
                let ready = UIApplication.shared.applicationState == .active &&
                    self.surface.window?.windowScene?.activationState == .foregroundActive &&
                    !self.surface.bounds.isEmpty && !self.surface.isHidden && !self.clearing &&
                    self.surface.displayLayer.isReadyForDisplay && controller.isPictureInPicturePossible
                if gate.shouldStart(ready: ready) {
                    self.report("request", controller)
                    controller.startPictureInPicture()
                }
                if tick % 8 == 7 { self.enqueue() }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled, let self, let controller, self.player === controller else { return }
            self.finish(error: gate.requested ? "系统未完成画中画启动，请重试。" : "画中画暂不可用，请关闭其他画中画并保持本页可见。")
        }
    }

    func stop() {
        resize?.cancel()
        resize = nil
        renderWidth = 0
        monitor?.cancel()
        monitor = nil
        let controller = player
        player = nil
        controller?.stopPictureInPicture()
        current = nil
        image = nil
        surface.accessibilityLabel = nil
        surface.isHidden = true
        // A rapid restart can overlap AVFoundation's asynchronous flush. Keep at most one
        // fresh frame and submit it only after the previous image has been removed.
        if !clearing {
            clearing = true
            Task {
                await output.clear()
                clearing = false
                if image != nil { enqueue() }
            }
        }
        if sessionActive {
            sessionActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func finish(error: String? = nil) {
        stop()
        onState?(false, error)
    }
}

extension CaptionPicture: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self] in self?.report("willStart",controller) }
    }
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self, controller] in
            guard let self, self.player === controller else {
                controller.stopPictureInPicture()
                return
            }
            self.report("didStart",controller)
            self.monitor?.cancel()
            // Refresh only the timestamp on quiet stretches. The pixels are reused until
            // the next caption arrives, and every new caption is enqueued immediately.
            self.monitor = Task { [weak self, weak controller] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self, let controller, self.player === controller else { return }
                    guard self.enqueue() else {
                        self.finish(error: "字幕显示中断，请重新开始。")
                        return
                    }
                }
            }
            self.onState?(true, nil)
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        let code = (error as NSError).code
        #if DEBUG
        let nested = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        print("LIVESTATS pipError=\((error as NSError).domain) \(code) child=\(nested?.domain ?? "-") \(nested?.code ?? 0)")
        #endif
        Task { @MainActor [weak self] in
            guard let self, self.player === controller else { return }
            self.finish(error: "系统未能打开画中画（\(code)），请关闭其他画中画后重试。")
        }
    }

    nonisolated func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self, self.player === controller else { return }
            self.report("willStop",controller)
            self.player = nil // AVKit is already stopping it.
            self.finish()
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        Task { @MainActor [weak self] in
            completionHandler(self?.surface.window != nil)
        }
    }
}

extension CaptionPicture: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        guard !playing else { return }
        // A live feed has no resumable history. Pause means end the entire capture session.
        Task { @MainActor [weak self] in
            guard let self, self.player === controller else { return }
            self.finish()
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ controller: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        guard newRenderSize.width > 0, newRenderSize.height > 0 else { return }
        Task { @MainActor [weak self, weak controller] in
            guard let self, let controller, self.player === controller else { return }
            self.resize?.cancel()
            self.resize = Task { [weak self, weak controller] in
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, let controller, self.player === controller, let frame = self.current else { return }
                self.renderWidth = min(CGFloat(newRenderSize.width), CGFloat(newRenderSize.height) * frame.ratio.aspect)
                self.show(primary: frame.primary, secondary: frame.secondary,
                          scale: frame.scale, style: frame.style, ratio: frame.ratio)
            }
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                skipByInterval skipInterval: CMTime, completion: @escaping () -> Void) {
        completion()
    }
}
