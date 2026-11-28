import Foundation

/// Producer-thread Voice Boost 2.
///
/// With a measured integrated loudness the gain is static: 80 Hz high-pass, fixed makeup gain toward the
/// target, then a slow soft-knee compressor that only touches loud passages and a -0.5 dBFS safety limiter.
/// There is no real-time AGC, so pauses never pump the noise floor up.
/// Without a measurement (fresh streams) it falls back to the adaptive `VoiceBoostProcessor`.
struct StaticLUFSVoiceBoost: Sendable {
    static let defaultTargetLUFS: Double = -14.0

    let makeupGainDB: Float
    let isUsingMeasuredLoudness: Bool

    private var fallback: VoiceBoostProcessor?
    private var hpfL: BiquadFilter
    private var hpfR: BiquadFilter
    private let makeupGain: Float
    private let attackCoeff: Float
    private let releaseCoeff: Float
    private let limiterReleaseCoeff: Float
    private var envelopePower: Float = 0
    private var limiterGain: Float = 1
    private var compressionDB: Float = 0

    private let thresholdDB: Float = -12.0
    private let ratio: Float = 2.5
    private let kneeDB: Float = 8.0
    private let ceiling: Float = 0.944

    init(
        sampleRate: Double = 44_100,
        measuredLUFS: Double?,
        targetLUFS: Double = defaultTargetLUFS,
        maxBoostDB: Double = 18,
        maxCutDB: Double = -18
    ) {
        hpfL = .highPass(frequency: 80, sampleRate: sampleRate)
        hpfR = .highPass(frequency: 80, sampleRate: sampleRate)
        attackCoeff = Float(exp(-1.0 / (sampleRate * 0.010)))
        releaseCoeff = Float(exp(-1.0 / (sampleRate * 0.150)))
        limiterReleaseCoeff = Float(exp(-1.0 / (sampleRate * 0.080)))
        if let measuredLUFS, measuredLUFS.isFinite, measuredLUFS > -70 {
            let gain = min(maxBoostDB, max(maxCutDB, targetLUFS - measuredLUFS))
            makeupGainDB = Float(gain)
            makeupGain = Float(pow(10.0, gain / 20.0))
            isUsingMeasuredLoudness = true
            fallback = nil
        } else {
            makeupGainDB = 0
            makeupGain = 1
            isUsingMeasuredLoudness = false
            fallback = VoiceBoostProcessor(sampleRate: sampleRate, targetLUFS: Float(targetLUFS))
        }
    }

    /// Net gain currently applied (makeup plus compressor reduction, or the fallback AGC gain).
    var appliedGainDB: Float {
        fallback?.appliedGainDB ?? makeupGainDB + compressionDB
    }

    mutating func reset() {
        fallback?.reset()
        hpfL.reset()
        hpfR.reset()
        envelopePower = 0
        limiterGain = 1
        compressionDB = 0
    }

    mutating func processInPlace(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        if fallback != nil {
            fallback?.processInPlace(left: left, right: right, frameCount: frameCount)
            return
        }
        var reductionDB: Float = compressionDB
        for i in 0..<frameCount {
            let l = hpfL.process(left[i]) * makeupGain
            let r = hpfR.process(right[i]) * makeupGain
            let power = 0.5 * (l * l + r * r)
            let coeff = power > envelopePower ? attackCoeff : releaseCoeff
            envelopePower = power + (envelopePower - power) * coeff
            reductionDB = Self.softKneeReductionDB(
                levelDB: 10 * log10f(max(envelopePower, 1e-10)),
                thresholdDB: thresholdDB,
                ratio: ratio,
                kneeDB: kneeDB
            )
            let gain = powf(10, reductionDB / 20)
            let outL = l * gain
            let outR = r * gain
            let peak = max(abs(outL), abs(outR))
            let target: Float = peak > ceiling ? ceiling / peak : 1
            limiterGain = target < limiterGain ? target : target + (limiterGain - target) * limiterReleaseCoeff
            left[i] = outL * limiterGain
            right[i] = outR * limiterGain
        }
        compressionDB = reductionDB
    }

    /// Gain change (≤ 0 dB) of a soft-knee downward compressor.
    static func softKneeReductionDB(levelDB: Float, thresholdDB: Float, ratio: Float, kneeDB: Float) -> Float {
        let over = levelDB - thresholdDB
        let slope = 1 / ratio - 1
        if 2 * over <= -kneeDB { return 0 }
        if 2 * abs(over) < kneeDB {
            let x = over + kneeDB / 2
            return slope * x * x / (2 * kneeDB)
        }
        return slope * over
    }
}
