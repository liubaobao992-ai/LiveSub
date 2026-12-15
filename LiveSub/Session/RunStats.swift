import UIKit
import AVFAudio

struct RunStats {
    var audio = AudioReport()
    var started = 0.0, elapsed = 0.0, pipStart: Double?, ready: Double?
    var samplesBackground = 0.0, elapsedBackground = 0.0, peakFootprint = 0.0
    var hottest = 0, drops = 0, original = 0, chinese = 0, routes = 0, gapCount = 0
    var restarts = 0
    var startCharge: Float?, charge: Float?
    var language = "—", port = "—", recognizer = "—", mode = "—"
    var window = false
    var lastTick = 0.0, noSignal = true

    @MainActor mutating func track(_ report: AudioReport, at now: Double, inBackground: Bool) {
        elapsed = now - started
        if !noSignal && !report.hasSignal(at: now) { gapCount += 1 }
        noSignal = !report.hasSignal(at: now)
        if inBackground {
            samplesBackground += max(0, report.audible - audio.audible)
            if lastTick > 0 { elapsedBackground += now - lastTick }
        }
        if lastTick == 0 || Int(lastTick) != Int(now) {
            port = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType.rawValue ?? "—"
            hottest = max(hottest, ProcessInfo.processInfo.thermalState.rawValue)
            let level = UIDevice.current.batteryLevel
            if level >= 0 {
                charge = level
                if startCharge == nil { startCharge = level }
            }
            peakFootprint = max(peakFootprint, Self.footprint())
        }
        audio = report
        lastTick = now
    }

    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : 0
    }

    var summary: String {
        "time=\(elapsed) callbacks=\(audio.received) seconds=\(audio.seconds) nonSilent=\(audio.audible) bgNonSilent=\(samplesBackground) db=\(audio.db) pts=\(audio.lastPTS ?? -1) fmt=\(audio.format) interruptions=\(audio.breaks) drops=\(audio.dropped+drops) captureDrops=\(audio.dropped) engineDrops=\(drops) overloadRestarts=\(restarts) invalid=\(audio.invalid) afterStop=\(audio.afterStop) SRC=\(original) language=\(language) ZH=\(chinese) pip=\(window) peakMiB=\(peakFootprint) thermal=\(hottest) battery=\(charge ?? -1) mode=\(mode) port=\(port) routes=\(routes) firstPTS=\(audio.firstPTS ?? -1)"
    }
}


enum LiveTest: String {
    case live = "实时字幕", picture = "仅测试画中画", audio = "仅检测内部音频", meter = "取音与浮窗联测"
}
