import Accelerate
import Foundation

/// Pitch-synchronous WSOLA (Waveform Similarity Overlap-Add) time-stretcher for spoken audio.
///
/// Replaces spectral phase-vocoding (`AVAudioUnitTimePitch`) with time-domain waveform-matched Hann
/// overlap-add so speech keeps its natural formant balance and consonant clarity across 0.5×–3.0×.
/// At 1.0× it bypasses directly to bit-identical passthrough with zero latency.
///
/// Real-time audio contract: all scratch and staging buffers are allocated once in `init`. `render` and
/// `reset` perform zero heap allocations, zero locks, and zero Objective-C/ARC traffic.
final class WSOLATimeStretcher: @unchecked Sendable {
    let sampleRate: Double
    let windowSize: Int
    let halfWindow: Int
    let searchRadius: Int

    private let decimation = 2
    private let corrLength: Int
    private let inCapacity: Int
    private let outCapacity: Int

    private let hann: UnsafeMutablePointer<Float>
    private let inL: UnsafeMutablePointer<Float>
    private let inR: UnsafeMutablePointer<Float>
    private let inMono: UnsafeMutablePointer<Float>
    private let outL: UnsafeMutablePointer<Float>
    private let outR: UnsafeMutablePointer<Float>
    private let outTailL: UnsafeMutablePointer<Float>
    private let outTailR: UnsafeMutablePointer<Float>
    private let refDec: UnsafeMutablePointer<Float>
    private let candDec: UnsafeMutablePointer<Float>
    private let candSq: UnsafeMutablePointer<Float>
    private let corr: UnsafeMutablePointer<Float>

    private var inCount = 0
    private var outRead = 0
    private var outWrite = 0
    private var hasTail = false
    private var nominalReadPos: Double = 0
    private var lastActualPos = 0

    init(sampleRate: Double = TimelineMapper.standard.sampleRateHz) {
        self.sampleRate = sampleRate
        let w = max(128, Int((sampleRate * 0.024).rounded()) & ~1)
        windowSize = w
        halfWindow = w / 2
        // ±12 ms covers vocal fundamentals down to ~83 Hz.
        searchRadius = max(64, Int((sampleRate * 0.012).rounded()))
        corrLength = halfWindow / decimation

        // Must hold a full 3.0× step + window + search margins + pull quantum.
        inCapacity = max(8192, Int(ceil(Double(halfWindow) * 3.0)) + windowSize + 2 * searchRadius + 4096)
        outCapacity = max(4096, windowSize * 4)

        let maxSearchCount = (2 * searchRadius) / decimation + 4
        let maxCandDec = corrLength + maxSearchCount + 4

        hann = .allocate(capacity: windowSize)
        for i in 0..<windowSize {
            // Exact COLA Hann window: hann[i] + hann[i + halfWindow] == 1.0.
            hann[i] = 0.5 * (1.0 - cos(2.0 * Float.pi * Float(i) / Float(windowSize)))
        }
        inL = .allocate(capacity: inCapacity)
        inR = .allocate(capacity: inCapacity)
        inMono = .allocate(capacity: inCapacity)
        outL = .allocate(capacity: outCapacity)
        outR = .allocate(capacity: outCapacity)
        outTailL = .allocate(capacity: halfWindow)
        outTailR = .allocate(capacity: halfWindow)
        refDec = .allocate(capacity: corrLength)
        candDec = .allocate(capacity: maxCandDec)
        candSq = .allocate(capacity: maxCandDec)
        corr = .allocate(capacity: maxSearchCount)
    }

    deinit {
        hann.deallocate()
        inL.deallocate()
        inR.deallocate()
        inMono.deallocate()
        outL.deallocate()
        outR.deallocate()
        outTailL.deallocate()
        outTailR.deallocate()
        refDec.deallocate()
        candDec.deallocate()
        candSq.deallocate()
        corr.deallocate()
    }

    var hasPendingAudio: Bool {
        outRead < outWrite || hasTail || inCount > 0
    }

    func reset() {
        inCount = 0
        outRead = 0
        outWrite = 0
        hasTail = false
        nominalReadPos = 0
        lastActualPos = 0
    }

    /// Produces up to `frameCount` stereo frames at `rate`, pulling source frames via `pull`.
    /// When `isEndOfStream()` becomes true after pulling, buffered WSOLA tail frames drain cleanly to completion.
    func render(
        left destL: UnsafeMutablePointer<Float>,
        right destR: UnsafeMutablePointer<Float>,
        frameCount: Int,
        rate: Float,
        isEndOfStream: () -> Bool = { false },
        pull: (_ dstL: UnsafeMutablePointer<Float>, _ dstR: UnsafeMutablePointer<Float>, _ maxFrames: Int) -> Int
    ) -> Int {
        guard frameCount > 0 else { return 0 }
        let clampedRate = min(max(rate, 0.5), 3.0)
        let isUnity = abs(clampedRate - 1.0) < 0.001

        // Fast path: 1.0× with no buffered WSOLA state passes directly through with zero latency.
        if isUnity, !hasTail, outRead == outWrite, inCount == 0 {
            return pull(destL, destR, frameCount)
        }

        var produced = 0
        while produced < frameCount {
            if outRead < outWrite {
                let take = min(frameCount - produced, outWrite - outRead)
                (destL + produced).update(from: outL + outRead, count: take)
                (destR + produced).update(from: outR + outRead, count: take)
                outRead += take
                produced += take
                if outRead == outWrite {
                    outRead = 0
                    outWrite = 0
                }
                continue
            }

            if isUnity {
                if hasTail {
                    if !finishTailToPassthrough(isEndOfStream: isEndOfStream, pull: pull) { break }
                    continue
                }
                if inCount > 0 {
                    let take = min(frameCount - produced, inCount)
                    (destL + produced).update(from: inL, count: take)
                    (destR + produced).update(from: inR, count: take)
                    discardInput(take)
                    produced += take
                    continue
                }
                let direct = pull(destL + produced, destR + produced, frameCount - produced)
                produced += direct
                break
            }

            if !hasTail {
                if !seedFirstFrame(rate: Double(clampedRate), isEndOfStream: isEndOfStream, pull: pull) { break }
                continue
            }

            if !stepWSOLA(rate: Double(clampedRate), isEndOfStream: isEndOfStream, pull: pull) { break }
        }
        return produced
    }

    // MARK: Private

    @discardableResult
    private func pullInput(
        upTo targetCount: Int,
        pull: (_ dstL: UnsafeMutablePointer<Float>, _ dstR: UnsafeMutablePointer<Float>, _ maxFrames: Int) -> Int
    ) -> Bool {
        let goal = min(targetCount, inCapacity)
        while inCount < goal {
            let room = inCapacity - inCount
            let n = pull(inL + inCount, inR + inCount, room)
            if n <= 0 { return inCount >= goal }
            var half: Float = 0.5
            vDSP_vasm(inL + inCount, 1, inR + inCount, 1, &half, inMono + inCount, 1, vDSP_Length(n))
            inCount += n
        }
        return true
    }

    private func discardInput(_ count: Int) {
        guard count > 0 else { return }
        if count >= inCount {
            inCount = 0
            return
        }
        let rem = inCount - count
        memmove(inL, inL + count, rem * MemoryLayout<Float>.size)
        memmove(inR, inR + count, rem * MemoryLayout<Float>.size)
        memmove(inMono, inMono + count, rem * MemoryLayout<Float>.size)
        inCount = rem
    }

    private func seedFirstFrame(
        rate: Double,
        isEndOfStream: () -> Bool,
        pull: (_ dstL: UnsafeMutablePointer<Float>, _ dstR: UnsafeMutablePointer<Float>, _ maxFrames: Int) -> Int
    ) -> Bool {
        pullInput(upTo: windowSize, pull: pull)
        guard inCount >= windowSize else {
            if isEndOfStream(), inCount > 0 {
                let n = min(inCount, outCapacity - outWrite)
                (outL + outWrite).update(from: inL, count: n)
                (outR + outWrite).update(from: inR, count: n)
                outWrite += n
                discardInput(n)
                return true
            }
            return false
        }
        (outL + outWrite).update(from: inL, count: halfWindow)
        (outR + outWrite).update(from: inR, count: halfWindow)
        outWrite += halfWindow
        vDSP_vmul(inL + halfWindow, 1, hann + halfWindow, 1, outTailL, 1, vDSP_Length(halfWindow))
        vDSP_vmul(inR + halfWindow, 1, hann + halfWindow, 1, outTailR, 1, vDSP_Length(halfWindow))
        hasTail = true
        lastActualPos = 0
        nominalReadPos = Double(halfWindow) * rate
        return true
    }

    private func finishTailToPassthrough(
        isEndOfStream: () -> Bool,
        pull: (_ dstL: UnsafeMutablePointer<Float>, _ dstR: UnsafeMutablePointer<Float>, _ maxFrames: Int) -> Int
    ) -> Bool {
        let naturalPos = lastActualPos + halfWindow
        let needed = naturalPos + halfWindow
        pullInput(upTo: needed, pull: pull)
        guard inCount >= needed else {
            guard isEndOfStream() else { return false }
            return drainTailAtEOF()
        }
        for i in 0..<halfWindow {
            let wIn = hann[i]
            outL[outWrite + i] = outTailL[i] + inL[naturalPos + i] * wIn
            outR[outWrite + i] = outTailR[i] + inR[naturalPos + i] * wIn
        }
        outWrite += halfWindow
        discardInput(needed)
        hasTail = false
        nominalReadPos = 0
        lastActualPos = 0
        return true
    }

    private func drainTailAtEOF() -> Bool {
        let naturalPos = lastActualPos + halfWindow
        let avail = max(0, min(halfWindow, inCount - naturalPos))
        for i in 0..<avail {
            outL[outWrite + i] = outTailL[i] + inL[naturalPos + i] * hann[i]
            outR[outWrite + i] = outTailR[i] + inR[naturalPos + i] * hann[i]
        }
        for i in avail..<halfWindow {
            outL[outWrite + i] = outTailL[i]
            outR[outWrite + i] = outTailR[i]
        }
        outWrite += halfWindow
        inCount = 0
        hasTail = false
        nominalReadPos = 0
        lastActualPos = 0
        return true
    }

    private func stepWSOLA(
        rate: Double,
        isEndOfStream: () -> Bool,
        pull: (_ dstL: UnsafeMutablePointer<Float>, _ dstR: UnsafeMutablePointer<Float>, _ maxFrames: Int) -> Int
    ) -> Bool {
        let target = Int(nominalReadPos.rounded())
        let naturalPos = lastActualPos + halfWindow
        let idealNeeded = max(naturalPos + halfWindow, target + searchRadius + windowSize)
        pullInput(upTo: idealNeeded, pull: pull)

        let minPos = max(0, target - searchRadius)
        let maxPos = min(inCount - windowSize, target + searchRadius)
        guard minPos <= maxPos else {
            return isEndOfStream() ? drainTailAtEOF() : false
        }

        var bestPos = min(max(target, minPos), maxPos)

        if naturalPos >= 0, naturalPos + halfWindow <= inCount {
            bestPos = findBestMatch(naturalPos: naturalPos, minPos: minPos, maxPos: maxPos, fallback: bestPos)
        }

        for i in 0..<halfWindow {
            let wIn = hann[i]
            outL[outWrite + i] = outTailL[i] + inL[bestPos + i] * wIn
            outR[outWrite + i] = outTailR[i] + inR[bestPos + i] * wIn
        }
        outWrite += halfWindow

        vDSP_vmul(inL + bestPos + halfWindow, 1, hann + halfWindow, 1, outTailL, 1, vDSP_Length(halfWindow))
        vDSP_vmul(inR + bestPos + halfWindow, 1, hann + halfWindow, 1, outTailR, 1, vDSP_Length(halfWindow))

        lastActualPos = bestPos
        nominalReadPos += Double(halfWindow) * rate

        let nextTarget = Int(nominalReadPos.rounded())
        let keepFrom = min(lastActualPos + halfWindow, max(0, nextTarget - searchRadius))
        if keepFrom > 0 {
            discardInput(keepFrom)
            lastActualPos -= keepFrom
            nominalReadPos -= Double(keepFrom)
        }
        return true
    }

    private func findBestMatch(naturalPos: Int, minPos: Int, maxPos: Int, fallback: Int) -> Int {
        for k in 0..<corrLength {
            refDec[k] = inMono[naturalPos + k * decimation]
        }
        var refEnergy: Float = 0
        vDSP_dotpr(refDec, 1, refDec, 1, &refEnergy, vDSP_Length(corrLength))
        guard refEnergy > 1e-8 else { return fallback }

        let searchCount = (maxPos - minPos) / decimation + 1
        guard searchCount > 0 else { return fallback }
        let candTotal = corrLength + searchCount
        for k in 0..<candTotal {
            let idx = minPos + k * decimation
            candDec[k] = idx < inCount ? inMono[idx] : 0
        }

        vDSP_conv(candDec, 1, refDec, 1, corr, 1, vDSP_Length(searchCount), vDSP_Length(corrLength))
        vDSP_vsq(candDec, 1, candSq, 1, vDSP_Length(candTotal))

        var winEnergy: Float = 0
        for k in 0..<corrLength { winEnergy += candSq[k] }

        var bestScore = -Float.greatestFiniteMagnitude
        var bestK = 0
        for k in 0..<searchCount {
            if k > 0 {
                winEnergy += candSq[k + corrLength - 1] - candSq[k - 1]
            }
            let score = corr[k] / sqrt(max(winEnergy, 1e-10))
            if score > bestScore {
                bestScore = score
                bestK = k
            }
        }

        let coarseBest = minPos + bestK * decimation
        let fineMin = max(minPos, coarseBest - decimation)
        let fineMax = min(maxPos, coarseBest + decimation)
        var bestFine = -Float.greatestFiniteMagnitude
        var bestPos = coarseBest
        let refPtr = inMono + naturalPos
        for p in fineMin...fineMax {
            var dot: Float = 0
            var energy: Float = 0
            let candPtr = inMono + p
            vDSP_dotpr(refPtr, 1, candPtr, 1, &dot, vDSP_Length(halfWindow))
            vDSP_dotpr(candPtr, 1, candPtr, 1, &energy, vDSP_Length(halfWindow))
            let score = dot / sqrt(max(energy, 1e-10))
            if score > bestFine {
                bestFine = score
                bestPos = p
            }
        }
        return bestPos
    }
}
