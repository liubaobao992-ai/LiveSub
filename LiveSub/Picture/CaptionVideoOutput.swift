import AVFoundation

/// No captured buffers enter this timeline. Input pixels remain immutable once submitted.
@MainActor
protocol CaptionVideoOutput {
    func enqueue(_ pixels: CVPixelBuffer) throws -> Bool
    func clear() async
}

@MainActor
func captionOutput(for layer: AVSampleBufferDisplayLayer) -> any CaptionVideoOutput {
    if #available(iOS 27.0, macCatalyst 27.0, *) {
        return CaptionTimeline(layer.sampleBufferRenderer)
    } else {
        return PreviewTimeline(layer.sampleBufferRenderer)
    }
}

private func captionSample(_ image: CVPixelBuffer, at time: CMTime) throws -> CMSampleBuffer {
    let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
    return try CMSampleBuffer(imageBuffer: image, formatDescription: CMVideoFormatDescription(imageBuffer: image),
                              sampleTiming: timing)
}

@available(iOS 27.0, macCatalyst 27.0, *)
private final class CaptionTimeline: CaptionVideoOutput {
    let clock = AVSampleBufferRenderSynchronizer()
    let receiver: AVSampleBufferVideoRenderer.Receiver

    init(_ renderer: AVSampleBufferVideoRenderer) {
        clock.delaysRateChangeUntilHasSufficientMediaData = false
        receiver = clock.sampleBufferReceiver(adding: renderer)
    }

    func enqueue(_ pixels: CVPixelBuffer) throws -> Bool {
        if clock.rate == 0 { clock.setRate(1, time: .invalid) }
        // Timestamp against the synchronizer. DisplayImmediately is only appropriate
        // for the older, unsynchronized display layer.
        for _ in 0..<2 {
            let sample = try captionSample(pixels, at: clock.currentTime())
            let result = receiver.enqueueImmediately(CMReadySampleBuffer(unsafeBuffer: sample))
            switch result {
            case .enqueued: return true
            case .cancelledDueToFlushRequiredToResume, .cancelledDueToFlush:
                receiver.flush()
            case .cancelledDueToError, .enqueuedWithDecodeFailures: return false
            @unknown default: return false
            }
        }
        return false
    }

    func clear() async {
        clock.rate = 0
        await receiver.flush(removingDisplayedImage: true)
    }
}

/// The iOS 26 simulator can exercise the UI without the iOS 27 capture frameworks.
@available(iOS, deprecated: 27.0)
@available(macCatalyst, deprecated: 27.0)
private final class PreviewTimeline: CaptionVideoOutput {
    let renderer: AVSampleBufferVideoRenderer

    init(_ renderer: AVSampleBufferVideoRenderer) { self.renderer = renderer }

    func enqueue(_ pixels: CVPixelBuffer) throws -> Bool {
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        let sample = try captionSample(pixels, at: CMClockGetTime(CMClockGetHostTimeClock()))
        sample.sampleAttachments[0][.displayImmediately] = true
        renderer.enqueue(sample)
        return renderer.status != .failed
    }

    func clear() async {
        await renderer.flush(removingDisplayedImage: true)
    }
}
