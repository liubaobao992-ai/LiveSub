import AVFoundation
import Speech

/// Source PTS detects seeks. Analyzer time advances by *converted* frames, avoiding
/// overlap and rounding errors across packets of different sample rates.
struct PCMInput {
    let target: AVAudioFormat
    private var source: AVAudioFormat?
    private var description: CMAudioFormatDescription?
    private(set) var expectedPTS: Double?
    private var converter: AVAudioConverter?
    private var frames: Int64 = 0
    var endTime: Double { Double(frames) / target.sampleRate }

    init(target: AVAudioFormat) { self.target = target }

    // AudioInbox still checks every incoming PTS and changes generation on
    // an actual discontinuity. Do not interpret deliberately omitted digital
    // silence as a seek when the next buffer reaches this converter.
    mutating func omittedSilence() { expectedPTS = nil }

    func needsReset(for sample: CMSampleBuffer) -> Bool {
        if let expectedPTS {
            let delta = sample.presentationTimeStamp.seconds - expectedPTS
            if delta < -0.08 || delta > 0.30 { return true }
        }
        if let description, let desc = sample.formatDescription {
            return !CFEqual(description, desc)
        }
        return false
    }

    mutating func convert(_ sample: CMSampleBuffer) throws -> AnalyzerInput? {
        guard sample.isValid, sample.dataReadiness == .ready,
              let desc = sample.formatDescription, desc.mediaType == .audio,
              desc.mediaSubType == .linearPCM,
              let streamInfo = CMAudioFormatDescriptionGetStreamBasicDescription(desc),
              case let asbd = streamInfo.pointee,
              (8000...192000).contains(asbd.mSampleRate),
              (1...8).contains(asbd.mChannelsPerFrame),
              sample.numSamples > 0, Double(sample.numSamples) <= asbd.mSampleRate * 0.25
        else { throw LanguageFailure.audioFormat }
        guard let format = source ?? AVAudioFormat(streamDescription: streamInfo) else {
            throw LanguageFailure.audioFormat
        }
        let count = AVAudioFrameCount(sample.numSamples)
        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
            throw LanguageFailure.audioFormat
        }
        input.frameLength = count
        let code = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: Int32(count), into: input.mutableAudioBufferList
        )
        guard code == noErr else { throw LanguageFailure.audioFormat }
        source = format
        description = desc
        let pts = sample.presentationTimeStamp.seconds
        expectedPTS = pts.isFinite ? pts + Double(count) / format.sampleRate : nil

        let output: AVAudioPCMBuffer
        if format == target {
            output = input
        } else {
            if converter == nil {
                converter = AVAudioConverter(from: format, to: target)
                converter?.primeMethod = .none
            }
            let size = AVAudioFrameCount(ceil(Double(count) * target.sampleRate / format.sampleRate)) + 32
            guard let converter, let pcm = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: size) else {
                throw LanguageFailure.audioFormat
            }
            var used = false
            var error: NSError?
            let status = converter.convert(to: pcm, error: &error) { _, state in
                if used { state.pointee = .noDataNow; return nil }
                used = true
                state.pointee = .haveData
                return input
            }
            guard status != .error, error == nil else { throw LanguageFailure.audioFormat }
            output = pcm
        }
        guard output.frameLength > 0 else { return nil }
        let start = CMTime(value: frames, timescale: CMTimeScale(target.sampleRate))
        frames += Int64(output.frameLength)
        return AnalyzerInput(buffer: output, bufferStartTime: start)
    }
}
