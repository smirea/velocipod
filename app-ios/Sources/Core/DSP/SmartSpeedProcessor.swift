import Accelerate
import Foundation

/// One block emitted by `SmartSpeedProcessor`. The pointers are only valid inside the `emit` callback.
struct SmartSpeedOutput {
    let left: UnsafePointer<Float>
    let right: UnsafePointer<Float>
    let frameCount: Int
    /// Source range `[sourceStartFrame, sourceEndFrame)` these output frames were produced from.
    let sourceStartFrame: Int64
    let sourceEndFrame: Int64
}

/// Producer-thread Smart Speed: removes part of every qualifying pause found by `SmartSpeedAnalyzer`.
///
/// Input is cut into 20 ms analysis frames. A silent frame with compression factor `f` keeps `n / f` of its
/// frames: the kept head is joined to the frame's own tail with a short equal-power crossfade, so the waveform
/// stays continuous into the next frame (no clicks). Fractional drops carry over between frames.
/// Each emitted block reports the exact source range it covers, which keeps the playback clock exact.
final class SmartSpeedProcessor {
    let analysisFrameCount: Int
    let crossfadeFrameCount: Int
    var strength: SmartSpeedAnalyzer.Strength
    private(set) var savedSourceFrames: Int64 = 0

    private var analyzer: SmartSpeedAnalyzer
    private let pendingLeft: UnsafeMutablePointer<Float>
    private let pendingRight: UnsafeMutablePointer<Float>
    private let outLeft: UnsafeMutablePointer<Float>
    private let outRight: UnsafeMutablePointer<Float>
    private let mono: UnsafeMutablePointer<Float>
    private let fadeOutGains: UnsafeMutablePointer<Float>
    private let fadeInGains: UnsafeMutablePointer<Float>
    private var pendingCount = 0
    private var pendingSourceStart: Int64 = 0
    private var dropDebt: Double = 0

    init(sampleRate: Double = 44_100, strength: SmartSpeedAnalyzer.Strength = .off) {
        analysisFrameCount = max(64, Int((sampleRate * 0.020).rounded()))
        crossfadeFrameCount = max(16, Int((sampleRate * 0.003).rounded()))
        self.strength = strength
        analyzer = SmartSpeedAnalyzer(frameDurationSeconds: Double(analysisFrameCount) / sampleRate)
        pendingLeft = .allocate(capacity: analysisFrameCount)
        pendingRight = .allocate(capacity: analysisFrameCount)
        outLeft = .allocate(capacity: analysisFrameCount)
        outRight = .allocate(capacity: analysisFrameCount)
        mono = .allocate(capacity: analysisFrameCount)
        fadeOutGains = .allocate(capacity: crossfadeFrameCount)
        fadeInGains = .allocate(capacity: crossfadeFrameCount)
        for i in 0..<crossfadeFrameCount {
            let theta = (Float(i) + 0.5) / Float(crossfadeFrameCount) * (Float.pi / 2)
            fadeOutGains[i] = cos(theta)
            fadeInGains[i] = sin(theta)
        }
    }

    deinit {
        pendingLeft.deallocate()
        pendingRight.deallocate()
        outLeft.deallocate()
        outRight.deallocate()
        mono.deallocate()
        fadeOutGains.deallocate()
        fadeInGains.deallocate()
    }

    /// Forgets buffered audio and analyzer state (after a seek). Keeps `savedSourceFrames`.
    func reset() {
        pendingCount = 0
        dropDebt = 0
        analyzer.reset()
    }

    /// Consumes `frameCount` input frames starting at `sourceStartFrame`. Input that does not continue the
    /// previous call's source range first drains the buffered partial frame, so ranges never straddle a jump.
    func process(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frameCount: Int,
        sourceStartFrame: Int64,
        emit: (SmartSpeedOutput) -> Void
    ) {
        if pendingCount > 0, sourceStartFrame != pendingSourceStart + Int64(pendingCount) {
            drain(emit: emit)
        }
        if pendingCount == 0 {
            pendingSourceStart = sourceStartFrame
        }
        var consumed = 0
        while consumed < frameCount {
            let take = min(analysisFrameCount - pendingCount, frameCount - consumed)
            (pendingLeft + pendingCount).update(from: left + consumed, count: take)
            (pendingRight + pendingCount).update(from: right + consumed, count: take)
            pendingCount += take
            consumed += take
            if pendingCount == analysisFrameCount {
                processPendingFrame(emit: emit)
            }
        }
    }

    /// Emits the buffered partial frame unchanged (end of stream or before a discontinuity).
    func drain(emit: (SmartSpeedOutput) -> Void) {
        guard pendingCount > 0 else { return }
        let start = pendingSourceStart
        emit(SmartSpeedOutput(
            left: pendingLeft,
            right: pendingRight,
            frameCount: pendingCount,
            sourceStartFrame: start,
            sourceEndFrame: start + Int64(pendingCount)
        ))
        pendingSourceStart = start + Int64(pendingCount)
        pendingCount = 0
    }

    private func processPendingFrame(emit: (SmartSpeedOutput) -> Void) {
        let n = analysisFrameCount
        let start = pendingSourceStart
        let end = start + Int64(n)
        defer {
            pendingCount = 0
            pendingSourceStart = end
        }

        var half: Float = 0.5
        vDSP_vasm(pendingLeft, 1, pendingRight, 1, &half, mono, 1, vDSP_Length(n))
        let factor = analyzer.analyze(rms: SmartSpeedAnalyzer.frameRMS(mono, count: n), strength: strength)

        var drop = 0
        if factor > 1.0 {
            dropDebt += Double(n) * (1.0 - 1.0 / factor)
            drop = min(Int(dropDebt), n - crossfadeFrameCount)
            dropDebt -= Double(drop)
        } else {
            dropDebt = 0
        }

        guard drop > 0 else {
            emit(SmartSpeedOutput(left: pendingLeft, right: pendingRight, frameCount: n, sourceStartFrame: start, sourceEndFrame: end))
            return
        }

        let keep = n - drop
        let fade = crossfadeFrameCount
        let head = keep - fade
        let tail = n - fade
        outLeft.update(from: pendingLeft, count: head)
        outRight.update(from: pendingRight, count: head)
        for i in 0..<fade {
            let gOut = fadeOutGains[i]
            let gIn = fadeInGains[i]
            outLeft[head + i] = pendingLeft[head + i] * gOut + pendingLeft[tail + i] * gIn
            outRight[head + i] = pendingRight[head + i] * gOut + pendingRight[tail + i] * gIn
        }
        savedSourceFrames += Int64(drop)
        emit(SmartSpeedOutput(left: outLeft, right: outRight, frameCount: keep, sourceStartFrame: start, sourceEndFrame: end))
    }
}

/// Equal-power gain curves used for skip-segment jumps and fades (θ sweeps 0…π/2 across the span).
enum EqualPowerCrossfade {
    /// `outgoing` fades out while `incoming` fades in; the result is written into `incoming`.
    static func mix(outgoing: UnsafePointer<Float>, into incoming: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        for i in 0..<frameCount {
            let theta = (Float(i) + 0.5) / Float(frameCount) * (Float.pi / 2)
            incoming[i] = outgoing[i] * cos(theta) + incoming[i] * sin(theta)
        }
    }

    static func fadeOut(_ samples: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        for i in 0..<frameCount {
            samples[i] *= cos((Float(i) + 0.5) / Float(frameCount) * (Float.pi / 2))
        }
    }

    /// Applies frames `[offset, offset + frameCount)` of a fade-in that lasts `totalFrames`.
    static func fadeIn(_ samples: UnsafeMutablePointer<Float>, frameCount: Int, offset: Int, totalFrames: Int) {
        guard totalFrames > 0 else { return }
        for i in 0..<frameCount {
            let position = offset + i
            guard position < totalFrames else { return }
            samples[i] *= sin((Float(position) + 0.5) / Float(totalFrames) * (Float.pi / 2))
        }
    }
}
