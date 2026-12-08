import Foundation

/// Smooth-attack lookahead brickwall limiter (5 ms default lookahead) for Voice Boost.
///
/// Tracks the exact sliding peak over the lookahead window via an O(1) monotonic deque so gain ramps
/// down smoothly before a transient exits the delay line instead of hard-clipping on a single sample.
final class LookaheadLimiter: @unchecked Sendable {
    let ceiling: Float
    let lookaheadFrames: Int

    private let capacity: Int
    private let mask: Int
    private let delayL: UnsafeMutablePointer<Float>
    private let delayR: UnsafeMutablePointer<Float>
    private let dequeIdx: UnsafeMutablePointer<Int64>
    private let dequeVal: UnsafeMutablePointer<Float>
    private let attackCoeff: Float
    private let releaseCoeff: Float

    private var writePos = 0
    private var sampleIndex: Int64 = 0
    private var dequeHead = 0
    private var dequeTail = 0
    private var envelopeGain: Float = 1.0

    init(
        sampleRate: Double = TimelineMapper.standard.sampleRateHz,
        ceiling: Float = 0.89125, // -1.0 dBFS true-peak headroom
        lookaheadSeconds: Double = 0.005,
        attackSeconds: Double = 0.001,
        releaseSeconds: Double = 0.080
    ) {
        self.ceiling = ceiling
        lookaheadFrames = max(1, Int((sampleRate * lookaheadSeconds).rounded()))
        var cap = 1
        while cap <= lookaheadFrames + 1 { cap <<= 1 }
        capacity = cap
        mask = cap - 1
        attackCoeff = Float(exp(-1.0 / (sampleRate * attackSeconds)))
        releaseCoeff = Float(exp(-1.0 / (sampleRate * releaseSeconds)))

        delayL = .allocate(capacity: cap)
        delayR = .allocate(capacity: cap)
        dequeIdx = .allocate(capacity: cap)
        dequeVal = .allocate(capacity: cap)
        delayL.initialize(repeating: 0, count: cap)
        delayR.initialize(repeating: 0, count: cap)
        dequeIdx.initialize(repeating: 0, count: cap)
        dequeVal.initialize(repeating: 0, count: cap)
    }

    deinit {
        delayL.deallocate()
        delayR.deallocate()
        dequeIdx.deallocate()
        dequeVal.deallocate()
    }

    func reset() {
        delayL.update(repeating: 0, count: capacity)
        delayR.update(repeating: 0, count: capacity)
        writePos = 0
        sampleIndex = 0
        dequeHead = 0
        dequeTail = 0
        envelopeGain = 1.0
    }

    @inline(__always)
    func processSample(left inL: Float, right inR: Float) -> (Float, Float) {
        let inPeak = max(abs(inL), abs(inR))
        let expireBefore = sampleIndex - Int64(lookaheadFrames)

        while dequeHead != dequeTail, dequeIdx[dequeHead & mask] <= expireBefore {
            dequeHead += 1
        }
        while dequeHead != dequeTail, dequeVal[(dequeTail - 1) & mask] <= inPeak {
            dequeTail -= 1
        }
        dequeIdx[dequeTail & mask] = sampleIndex
        dequeVal[dequeTail & mask] = inPeak
        dequeTail += 1
        sampleIndex += 1

        let windowPeak = dequeVal[dequeHead & mask]
        let targetGain: Float = windowPeak > ceiling ? ceiling / windowPeak : 1.0
        let coeff = targetGain < envelopeGain ? attackCoeff : releaseCoeff
        envelopeGain = targetGain + (envelopeGain - targetGain) * coeff

        let readPos = (writePos + capacity - lookaheadFrames) & mask
        let delayedL = delayL[readPos]
        let delayedR = delayR[readPos]
        delayL[writePos] = inL
        delayR[writePos] = inR
        writePos = (writePos + 1) & mask

        let outPeak = max(abs(delayedL), abs(delayedR))
        let gain = outPeak * envelopeGain > ceiling ? ceiling / outPeak : envelopeGain
        return (delayedL * gain, delayedR * gain)
    }
}
