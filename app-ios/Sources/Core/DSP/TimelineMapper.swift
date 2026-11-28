import Foundation

/// Exact `Int64` frame ↔ seconds conversion for the playback timeline.
/// Whole seconds and the sub-second remainder are converted separately so 60+ hour books (~1e10 frames at
/// 44.1 kHz, far past `UInt32.max`) stay frame-accurate in both directions.
struct TimelineMapper: Hashable, Sendable {
    static let standard = TimelineMapper(sampleRate: 44_100)

    let sampleRate: Int64

    init(sampleRate: Int64) {
        precondition(sampleRate > 0)
        self.sampleRate = sampleRate
    }

    var sampleRateHz: Double { Double(sampleRate) }

    func seconds(forFrames frames: Int64) -> Double {
        Double(frames / sampleRate) + Double(frames % sampleRate) / Double(sampleRate)
    }

    /// Non-finite and negative inputs map to frame 0.
    func frames(forSeconds seconds: Double) -> Int64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let whole = seconds.rounded(.down)
        guard whole < Double(Int64.max / sampleRate) - 1 else { return .max }
        let remainder = Int64(((seconds - whole) * Double(sampleRate)).rounded())
        return Int64(whole) * sampleRate + remainder
    }

    func clamp(_ frame: Int64, lengthFrames: Int64) -> Int64 {
        min(max(0, frame), max(0, lengthFrames))
    }
}
