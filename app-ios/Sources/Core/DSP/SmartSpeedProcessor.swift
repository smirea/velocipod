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
/// When `strength == .off` input passes straight through with zero buffering. When active, a 2-frame
/// (40 ms) lookahead queue cancels compression before speech resumes so word onsets and plosives stay
/// intact, and compressed pause frames use phase-aligned 10 ms equal-power crossfades so room tone stays
/// smooth instead of buzzing.
final class SmartSpeedProcessor {
    let analysisFrameCount: Int
    let crossfadeFrameCount: Int
    let lookaheadFrameCount = 2
    var strength: SmartSpeedAnalyzer.Strength
    private(set) var savedSourceFrames: Int64 = 0

    private final class QueuedFrame {
        let left: UnsafeMutablePointer<Float>
        let right: UnsafeMutablePointer<Float>
        let mono: UnsafeMutablePointer<Float>
        var sourceStart: Int64 = 0
        var factor: Double = 1.0

        init(capacity: Int) {
            left = .allocate(capacity: capacity)
            right = .allocate(capacity: capacity)
            mono = .allocate(capacity: capacity)
        }

        deinit {
            left.deallocate()
            right.deallocate()
            mono.deallocate()
        }
    }

    private var analyzer: SmartSpeedAnalyzer
    private let minKeepFrameCount: Int
    private let searchRadius: Int
    private let queueCapacity: Int
    private let queue: [QueuedFrame]
    private var queueHead = 0
    private var queueCount = 0

    private let pendingLeft: UnsafeMutablePointer<Float>
    private let pendingRight: UnsafeMutablePointer<Float>
    private let outLeft: UnsafeMutablePointer<Float>
    private let outRight: UnsafeMutablePointer<Float>
    private var pendingCount = 0
    private var pendingSourceStart: Int64 = 0
    private var dropDebt: Double = 0

    init(sampleRate: Double = TimelineMapper.standard.sampleRateHz, strength: SmartSpeedAnalyzer.Strength = .off) {
        let frameCount = max(64, Int((sampleRate * 0.020).rounded()))
        analysisFrameCount = frameCount
        crossfadeFrameCount = max(32, Int((sampleRate * 0.010).rounded()))
        minKeepFrameCount = max(32, Int((sampleRate * 0.005).rounded()))
        searchRadius = max(16, Int((sampleRate * 0.003).rounded()))
        self.strength = strength
        analyzer = SmartSpeedAnalyzer(frameDurationSeconds: Double(frameCount) / sampleRate)

        let cap = lookaheadFrameCount + 1
        queueCapacity = cap
        queue = (0..<cap).map { _ in QueuedFrame(capacity: frameCount) }
        pendingLeft = .allocate(capacity: frameCount)
        pendingRight = .allocate(capacity: frameCount)
        outLeft = .allocate(capacity: frameCount)
        outRight = .allocate(capacity: frameCount)
    }

    deinit {
        pendingLeft.deallocate()
        pendingRight.deallocate()
        outLeft.deallocate()
        outRight.deallocate()
    }

    /// Forgets buffered audio and analyzer state (after a seek). Keeps `savedSourceFrames`.
    func reset() {
        queueHead = 0
        queueCount = 0
        pendingCount = 0
        dropDebt = 0
        analyzer.reset()
    }

    /// Consumes `frameCount` input frames starting at `sourceStartFrame`. Input that does not continue the
    /// previous call's source range first drains the buffered frames, so ranges never straddle a jump.
    func process(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frameCount: Int,
        sourceStartFrame: Int64,
        emit: (SmartSpeedOutput) -> Void
    ) {
        guard frameCount > 0 else { return }
        if strength == .off {
            if queueCount > 0 || pendingCount > 0 {
                drain(emit: emit)
            }
            emit(SmartSpeedOutput(
                left: left,
                right: right,
                frameCount: frameCount,
                sourceStartFrame: sourceStartFrame,
                sourceEndFrame: sourceStartFrame + Int64(frameCount)
            ))
            return
        }

        if pendingCount > 0, sourceStartFrame != pendingSourceStart + Int64(pendingCount) {
            drain(emit: emit)
        } else if pendingCount == 0, queueCount > 0 {
            let lastSlot = queue[(queueHead + queueCount - 1) % queueCapacity]
            if sourceStartFrame != lastSlot.sourceStart + Int64(analysisFrameCount) {
                drain(emit: emit)
            }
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
                enqueuePendingFrame(emit: emit)
            }
        }
    }

    /// Emits all buffered lookahead and partial frames unchanged (end of stream or before a discontinuity).
    func drain(emit: (SmartSpeedOutput) -> Void) {
        while queueCount > 0 {
            let slot = queue[queueHead]
            queueHead = (queueHead + 1) % queueCapacity
            queueCount -= 1
            emitSlot(slot, forceUncompressed: true, emit: emit)
        }
        dropDebt = 0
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

    private func enqueuePendingFrame(emit: (SmartSpeedOutput) -> Void) {
        let n = analysisFrameCount
        let start = pendingSourceStart
        let end = start + Int64(n)
        defer {
            pendingCount = 0
            pendingSourceStart = end
        }

        let slot = queue[(queueHead + queueCount) % queueCapacity]
        slot.left.update(from: pendingLeft, count: n)
        slot.right.update(from: pendingRight, count: n)
        var half: Float = 0.5
        vDSP_vasm(pendingLeft, 1, pendingRight, 1, &half, slot.mono, 1, vDSP_Length(n))
        slot.sourceStart = start
        let factor = analyzer.analyze(rms: SmartSpeedAnalyzer.frameRMS(slot.mono, count: n), strength: strength)
        slot.factor = factor

        // Speech onset lookahead: cancel compression on queued frames leading into speech so plosives stay crisp.
        if factor <= 1.0 {
            for offset in 0..<queueCount {
                queue[(queueHead + offset) % queueCapacity].factor = 1.0
            }
        }

        queueCount += 1
        while queueCount > lookaheadFrameCount {
            let ready = queue[queueHead]
            queueHead = (queueHead + 1) % queueCapacity
            queueCount -= 1
            emitSlot(ready, forceUncompressed: false, emit: emit)
        }
    }

    private func emitSlot(_ slot: QueuedFrame, forceUncompressed: Bool, emit: (SmartSpeedOutput) -> Void) {
        let n = analysisFrameCount
        let start = slot.sourceStart
        let end = start + Int64(n)
        let factor = forceUncompressed ? 1.0 : slot.factor

        guard factor > 1.0 else {
            dropDebt = 0
            emit(SmartSpeedOutput(left: slot.left, right: slot.right, frameCount: n, sourceStartFrame: start, sourceEndFrame: end))
            return
        }

        dropDebt += Double(n) * (1.0 - 1.0 / factor)
        let maxDrop = n - min(minKeepFrameCount, n / 2)
        let targetDrop = min(Int(dropDebt), maxDrop)
        guard targetDrop > 0 else {
            emit(SmartSpeedOutput(left: slot.left, right: slot.right, frameCount: n, sourceStartFrame: start, sourceEndFrame: end))
            return
        }

        let nominalKeep = n - targetDrop
        let fade = min(crossfadeFrameCount, nominalKeep)
        let tail = n - fade
        let nominalHead = nominalKeep - fade

        // Phase-align the fading-out head against the fading-in tail so room tone stays smooth,
        // while keeping the output's final sample pinned to `slot[n - 1]` for frame-boundary continuity.
        let minHead = max(0, nominalHead - searchRadius)
        let maxHead = min(n - fade - 1, nominalHead + searchRadius)
        var bestHead = min(max(nominalHead, minHead), maxHead)
        if minHead < maxHead {
            let tailPtr = slot.mono + tail
            var tailEnergy: Float = 0
            vDSP_dotpr(tailPtr, 1, tailPtr, 1, &tailEnergy, vDSP_Length(fade))
            if tailEnergy > 1e-10 {
                var bestScore = -Float.greatestFiniteMagnitude
                for h in minHead...maxHead {
                    var dot: Float = 0
                    var headEnergy: Float = 0
                    let headPtr = slot.mono + h
                    vDSP_dotpr(headPtr, 1, tailPtr, 1, &dot, vDSP_Length(fade))
                    vDSP_dotpr(headPtr, 1, headPtr, 1, &headEnergy, vDSP_Length(fade))
                    let score = dot / sqrt(max(headEnergy, 1e-12))
                    if score > bestScore {
                        bestScore = score
                        bestHead = h
                    }
                }
            }
        }

        let keep = bestHead + fade
        let actualDrop = n - keep
        dropDebt -= Double(actualDrop)

        if bestHead > 0 {
            outLeft.update(from: slot.left, count: bestHead)
            outRight.update(from: slot.right, count: bestHead)
        }
        let invFade = (Float.pi / 2) / Float(fade)
        for i in 0..<fade {
            let theta = (Float(i) + 0.5) * invFade
            let gOut = cos(theta)
            let gIn = sin(theta)
            outLeft[bestHead + i] = slot.left[bestHead + i] * gOut + slot.left[tail + i] * gIn
            outRight[bestHead + i] = slot.right[bestHead + i] * gOut + slot.right[tail + i] * gIn
        }

        savedSourceFrames += Int64(actualDrop)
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
