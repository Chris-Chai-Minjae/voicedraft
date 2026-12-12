import Foundation

/// Host-clock seconds shared by mic, ScreenCaptureKit audio, and video. Pauses remove time, not just samples.
struct MediaTimeline {
    private var origin: Double = 0
    private var pauses: [(start: Double, end: Double)] = []
    private var pauseStart: Double?

    mutating func begin(at time: Double) { origin = time; pauses = []; pauseStart = nil }
    mutating func setPaused(_ value: Bool, at time: Double) {
        if value, pauseStart == nil { pauseStart = time }
        if !value, let start = pauseStart { pauses.append((start, max(start, time))); pauseStart = nil }
    }
    func offset(at time: Double, duration: Double = 0) -> Double? {
        guard time.isFinite, time >= origin else { return nil }
        var removed = 0.0
        for pause in pauses {
            if time < pause.start, time + duration > pause.start { return nil }
            if time >= pause.start, time < pause.end { return nil }
            if time >= pause.end { removed += pause.end - pause.start }
        }
        if let pauseStart, time >= pauseStart || time + duration > pauseStart { return nil }
        return max(0, time - origin - removed)
    }
    func duration(at time: Double) -> Double {
        let end = min(time, pauseStart ?? time)
        return max(0, end - origin - pauses.reduce(0) { $0 + $1.end - $1.start })
    }
}
