import AVFoundation
import Accelerate

/// Contains no audio data, source names, screen information or text.
struct AudioReport: Equatable {
    var format = "—"
    var received = 0, invalid = 0, dropped = 0, breaks = 0, afterStop = 0
    var seconds = 0.0, audible = 0.0, db = -100.0
    var firstPTS: Double?, lastPTS: Double?, lastSound: Double?, lastSignal: Double?, lastArrival: Double?
    var generation = 0
    var zeroSeconds = 0.0
    // Suppress only extended digital zero after the normal finalization window.
    // Any nonzero sample, even below the displayed dB floor, resumes the feed.
    static let silenceWindow = 3.15
    var shouldAnalyze: Bool { zeroSeconds < Self.silenceWindow }
    func recentSignal(at now: Double) -> Bool {
        shouldAnalyze && (lastSignal.map { now - $0 < Self.silenceWindow } ?? false)
    }
    func hasSignal(at t: Double) -> Bool { lastSignal.map { t - $0 < 1.25 } ?? false }
    func status(at t: Double) -> String {
        if let lastSound, t - lastSound < 1.25 { return "有声音" }
        if hasSignal(at: t) { return "声音较轻" }
        if invalid > 0 && seconds == 0 { return "音频格式不可用" }
        guard let arrival = lastArrival, t - arrival < 1.25 else { return "没有音频" }
        return "当前静音"
    }
}

struct PacketInfo {
    let pts: Double, duration: Double, db: Double, format: String
    let silent: Bool
    init?(_ sample: CMSampleBuffer) {
        guard sample.isValid, sample.dataReadiness == .ready,
              let desc = sample.formatDescription, desc.mediaType == .audio,
              let a = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
              a.mFormatID == kAudioFormatLinearPCM, a.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              (1...8).contains(a.mChannelsPerFrame), (8000...192000).contains(a.mSampleRate),
              sample.numSamples > 0, Double(sample.numSamples) <= a.mSampleRate * 0.25,
              sample.presentationTimeStamp.isNumeric else { return nil }
        let float = a.mFormatFlags & kAudioFormatFlagIsFloat != 0
        guard (float && a.mBitsPerChannel == 32) ||
                (!float && a.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0 && a.mBitsPerChannel == 16) else { return nil }
        var energy: Double = 0
        var count = 0
        do {
            try sample.withAudioBufferList(flags: .audioBufferListAssure16ByteAlignment) { list, _ in
                for buffer in list {
                    guard let data = buffer.mData else { continue }
                    let n = Int(buffer.mDataByteSize) / (float ? 4 : 2)
                    guard n > 0 else { continue }
                    if float {
                        var power: Float = 0
                        vDSP_svesq(data.assumingMemoryBound(to: Float.self), 1, &power, vDSP_Length(n))
                        energy += Double(power)
                    } else {
                        for v in UnsafeBufferPointer(start: data.assumingMemoryBound(to: Int16.self), count: n) {
                            let f = Double(v) / 32768
                            energy += f * f
                        }
                    }
                    count += n
                }
            }
        } catch { return nil }
        guard count > 0, energy.isFinite else { return nil }
        silent = energy == 0
        pts = sample.presentationTimeStamp.seconds
        duration = Double(sample.numSamples) / a.mSampleRate
        db = max(-100, 10 * log10(max(1e-10, energy / Double(count))))
        let layout = a.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 ? "I" : "P"
        format = "\(Int(a.mSampleRate)) Hz · \(a.mChannelsPerFrame) ch · \(float ? "F32" : "S16")\(layout)"
    }
}

/// One producer, one main-thread consumer. Never dispatch an unbounded stream
/// of closures retaining buffers. Drop stale samples even when no new ones arrive.
final class AudioInbox: @unchecked Sendable {
    typealias Chunk = (sample: CMSampleBuffer, arrival: Double, length: Double)
    private let lock = NSLock()
    private var packets: [Chunk] = []
    private var queued = 0.0
    private var report = AudioReport()
    private var expected: Double?
    private var active = false
    private var paused = false
    private var epoch: UInt64 = 0

    func open() {
        lock.withLock {
            report = AudioReport(); resetPending(); active = true; paused = false
        }
    }

    func close() {
        lock.withLock { active = false; resetPending() }
    }

    func reset(paused: Bool = false) {
        lock.withLock {
            guard active else { return }
            self.paused = paused
            resetPending()
            report.breaks += 1
            report.lastSound = nil; report.lastSignal = nil; report.lastArrival = nil; report.db = -100
        }
    }

    private func resetPending() {
        epoch &+= 1
        queued = 0; packets.removeAll(); expected = nil
        report.generation += 1
        report.zeroSeconds = 0
    }

    func receive(_ sample: CMSampleBuffer, at now: Double = ProcessInfo.processInfo.systemUptime) {
        let stamp: UInt64? = lock.withLock {
            guard active else { report.afterStop += 1; return nil }
            return paused ? nil : epoch
        }
        guard let stamp else { return }
        let info = PacketInfo(sample)
        lock.withLock {
            guard active, !paused, stamp == epoch else { return }
            report.received += 1
            guard let info else { report.invalid += 1; return }
            if let expected, info.pts < expected - 0.08 || info.pts > expected + 0.30 ||
                report.format != info.format || now - (report.lastArrival ?? now) > 0.8 {
                resetPending()
                report.breaks += 1
                report.lastSound = nil; report.lastSignal = nil
            }
            expected = info.pts + info.duration
            report.format = info.format; report.lastPTS = info.pts
            if report.firstPTS == nil { report.firstPTS = info.pts }
            report.lastArrival = now; report.db = info.db
            report.seconds += info.duration
            report.zeroSeconds = info.silent ? report.zeroSeconds + info.duration : 0
            // Meter thresholds affect only the displayed activity and counters.
            if info.db > -80 { report.lastSignal = now }
            if info.db > -50 { report.audible += info.duration; report.lastSound = now }
            queued += info.duration
            packets.append((sample, now, info.duration))
            trim(now)
        }
    }

    private func trim(_ now: Double) {
        var removed = 0
        while let first = packets.first, queued > 0.65 || packets.count > 96 || now - first.arrival > 0.8 {
            queued -= packets.removeFirst().length; removed += 1
        }
        if removed > 0 { report.dropped += removed; report.generation += 1 }
    }

    func pull(at now: Double = ProcessInfo.processInfo.systemUptime) -> (AudioReport, [CMSampleBuffer]) {
        lock.withLock {
            trim(now)
            let batch = packets.map(\.sample)
            packets.removeAll(keepingCapacity: true); queued = 0
            return (report, batch)
        }
    }
}
