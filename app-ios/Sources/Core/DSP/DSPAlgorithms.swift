import Accelerate
import Foundation

enum SkipSegmentKind: String, Codable, Hashable, Sendable {
    case intro
    case outro
    case ad
    case sponsor
    case manual
}

struct SkipSegment: Codable, Hashable, Sendable {
    let startSeconds: Double
    let endSeconds: Double
    let kind: SkipSegmentKind
    let confidence: Double?
    let label: String?
    var enabled: Bool

    init(
        startSeconds: Double,
        endSeconds: Double,
        kind: SkipSegmentKind,
        confidence: Double? = nil,
        label: String? = nil,
        enabled: Bool = true
    ) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.kind = kind
        self.confidence = confidence
        self.label = label
        self.enabled = enabled
    }
}

/// Resolves intro/outro + ad skip ranges deterministically without infinite skip loops when the user scrubs back.
enum SkipSegmentResolver {
    static func effectiveSegments(
        explicit: [SkipSegment],
        introSkipSeconds: Double,
        outroSkipSeconds: Double,
        durationSeconds: Double
    ) -> [SkipSegment] {
        var result = explicit.filter { $0.enabled && $0.endSeconds > $0.startSeconds }
        if introSkipSeconds > 0, durationSeconds > introSkipSeconds + 5 {
            result.append(SkipSegment(startSeconds: 0, endSeconds: introSkipSeconds, kind: .intro, label: "Intro"))
        }
        if outroSkipSeconds > 0, durationSeconds > outroSkipSeconds + 5 {
            result.append(SkipSegment(
                startSeconds: max(0, durationSeconds - outroSkipSeconds),
                endSeconds: durationSeconds,
                kind: .outro,
                label: "Outro"
            ))
        }
        return merge(result)
    }

    /// Returns the skip target if `positionSeconds` falls inside an active, un-bypassed skip segment.
    static func targetToSkip(
        at positionSeconds: Double,
        segments: [SkipSegment],
        bypassedStarts: Set<Int> = []
    ) -> SkipSegment? {
        for segment in segments where segment.enabled {
            let key = Int(segment.startSeconds.rounded())
            if bypassedStarts.contains(key) { continue }
            if positionSeconds >= segment.startSeconds && positionSeconds < segment.endSeconds - 0.15 {
                return segment
            }
        }
        return nil
    }

    private static func merge(_ input: [SkipSegment]) -> [SkipSegment] {
        let sorted = input.sorted { $0.startSeconds < $1.startSeconds }
        var merged: [SkipSegment] = []
        for seg in sorted {
            if let last = merged.last, seg.startSeconds <= last.endSeconds + 0.05, last.kind == seg.kind {
                merged[merged.count - 1] = SkipSegment(
                    startSeconds: last.startSeconds,
                    endSeconds: max(last.endSeconds, seg.endSeconds),
                    kind: last.kind,
                    confidence: last.confidence,
                    label: last.label,
                    enabled: true
                )
            } else {
                merged.append(seg)
            }
        }
        return merged
    }
}

/// Direct Form II transposed biquad filter (zero heap allocation in `process`).
struct BiquadFilter: Sendable {
    let b0: Float
    let b1: Float
    let b2: Float
    let a1: Float
    let a2: Float
    private var z1: Float = 0
    private var z2: Float = 0

    init(b0: Float, b1: Float, b2: Float, a1: Float, a2: Float) {
        self.b0 = b0
        self.b1 = b1
        self.b2 = b2
        self.a1 = a1
        self.a2 = a2
    }

    mutating func reset() {
        z1 = 0
        z2 = 0
    }

    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    /// Second-order Butterworth high-pass filter (e.g. 80 Hz rumble removal).
    static func highPass(frequency: Double, sampleRate: Double, q: Double = 0.70710678) -> BiquadFilter {
        let w0 = 2.0 * Double.pi * frequency / sampleRate
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let alpha = sinW0 / (2.0 * q)
        let a0 = 1.0 + alpha
        return BiquadFilter(
            b0: Float(((1.0 + cosW0) / 2.0) / a0),
            b1: Float((-(1.0 + cosW0)) / a0),
            b2: Float(((1.0 + cosW0) / 2.0) / a0),
            a1: Float((-2.0 * cosW0) / a0),
            a2: Float((1.0 - alpha) / a0)
        )
    }

    /// Peaking EQ filter (e.g. subtle vocal presence boost around 2.8 kHz).
    static func peakingEQ(frequency: Double, sampleRate: Double, gainDB: Double, q: Double = 1.0) -> BiquadFilter {
        let a = pow(10.0, gainDB / 40.0)
        let w0 = 2.0 * Double.pi * frequency / sampleRate
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let alpha = sinW0 / (2.0 * q)
        let a0 = 1.0 + alpha / a
        return BiquadFilter(
            b0: Float((1.0 + alpha * a) / a0),
            b1: Float((-2.0 * cosW0) / a0),
            b2: Float((1.0 - alpha * a) / a0),
            a1: Float((-2.0 * cosW0) / a0),
            a2: Float((1.0 - alpha / a) / a0)
        )
    }

    /// ITU-R BS.1770-4 K-weighting stage 1 (high shelf +4 dB above ~1681 Hz) at 48 kHz / 44.1 kHz.
    static func bs1770PreFilter(sampleRate: Double) -> BiquadFilter {
        let db = 3.999843853973347
        let f0 = 1681.974450955533
        let q = 0.7071752369554196
        let k = tan(Double.pi * f0 / sampleRate)
        let vh = pow(10.0, db / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        let a0 = 1.0 + k / q + k * k
        return BiquadFilter(
            b0: Float((vh + vb * k / q + k * k) / a0),
            b1: Float((2.0 * (k * k - vh)) / a0),
            b2: Float((vh - vb * k / q + k * k) / a0),
            a1: Float((2.0 * (k * k - 1.0)) / a0),
            a2: Float((1.0 - k / q + k * k) / a0)
        )
    }

    /// ITU-R BS.1770-4 K-weighting stage 2 (revised low-frequency B-curve high-pass ~38 Hz).
    static func bs1770RLBFilter(sampleRate: Double) -> BiquadFilter {
        let f0 = 38.13547087602444
        let q = 0.5003270373238773
        let k = tan(Double.pi * f0 / sampleRate)
        let a0 = 1.0 + k / q + k * k
        return BiquadFilter(
            b0: Float(1.0 / a0),
            b1: Float(-2.0 / a0),
            b2: Float(1.0 / a0),
            a1: Float((2.0 * (k * k - 1.0)) / a0),
            a2: Float((1.0 - k / q + k * k) / a0)
        )
    }
}

/// Real-time adaptive silence classifier for Smart Speed (Overcast-style proportional pause compression).
/// Tracks a slow-drifting background noise floor and applies speech hang-time so breaths and consonants stay natural.
struct SmartSpeedAnalyzer: Sendable {
    enum Strength: String, Codable, Hashable, Sendable, CaseIterable {
        case off
        case gentle
        case normal
        case strong

        /// Target compression factor applied to qualifying silences (e.g. 2.5x means 60% of the pause is removed).
        var silenceCompressionFactor: Double {
            switch self {
            case .off: 1.0
            case .gentle: 1.8
            case .normal: 2.6
            case .strong: 3.5
            }
        }

        /// Margin above adaptive noise floor (in dB) below which a frame counts as silence.
        var thresholdMarginDB: Float {
            switch self {
            case .off: 0
            case .gentle: 6.0
            case .normal: 8.5
            case .strong: 11.0
            }
        }
    }

    private(set) var noiseFloorDB: Float = -55.0
    private(set) var speechLevelDB: Float = -18.0
    private var consecutiveSilentFrames = 0
    private var speechHangFramesRemaining = 0
    private var recentEnergyVariance: Float = 0
    private var previousEnergyDB: Float = -45.0
    private var sustainedMusicFrames = 0

    let frameDurationSeconds: Double
    /// Minimum contiguous silence (~160 ms) before compression engages.
    let minimumSilenceFrames: Int
    /// Speech padding (~80 ms) preserved after speech stops so word tails aren't clipped.
    let speechHangFrames: Int

    init(frameDurationSeconds: Double = 0.020) {
        self.frameDurationSeconds = frameDurationSeconds
        self.minimumSilenceFrames = max(1, Int((0.160 / frameDurationSeconds).rounded()))
        self.speechHangFrames = max(1, Int((0.080 / frameDurationSeconds).rounded()))
    }

    mutating func reset() {
        noiseFloorDB = -55.0
        speechLevelDB = -18.0
        consecutiveSilentFrames = 0
        speechHangFramesRemaining = 0
        recentEnergyVariance = 0
        previousEnergyDB = -45.0
        sustainedMusicFrames = 0
    }

    /// Analyzes one PCM frame (20 ms) and returns the instantaneous time-compression factor (`1.0` for speech/music,
    /// `> 1.0` for qualifying pauses).
    mutating func analyze(rms: Float, strength: Strength) -> Double {
        guard strength != .off else { return 1.0 }
        let clampedRMS = max(rms, 1e-6)
        let db = 20.0 * log10(clampedRMS)

        let delta = abs(db - previousEnergyDB)
        previousEnergyDB = db
        recentEnergyVariance = recentEnergyVariance * 0.92 + delta * 0.08

        // Anchor noiseFloorDB to genuine room tone: cap downward at -58 dB so digital-zero mute edits never
        // make real -52 dB room tone look like speech, and only drift upward on quiet frames (< -34 dB)
        // capped at -42 dB so continuous banter never pulls silence into quiet speech.
        if db < noiseFloorDB {
            noiseFloorDB = max(-58.0, noiseFloorDB * 0.88 + db * 0.12)
        } else if db < -34.0 {
            noiseFloorDB = min(-42.0, noiseFloorDB * 0.999 + db * 0.001)
        }

        if db > -34.0 && db > noiseFloorDB + 14.0 {
            speechLevelDB = speechLevelDB * 0.985 + db * 0.015
        }

        // Music guard: loud, steady signal with very low energy modulation -> back off.
        if db > -30.0 && recentEnergyVariance < 1.2 {
            sustainedMusicFrames = min(sustainedMusicFrames + 1, 100)
        } else {
            sustainedMusicFrames = max(sustainedMusicFrames - 2, 0)
        }
        if sustainedMusicFrames > 25 {
            consecutiveSilentFrames = 0
            return 1.0
        }

        // Never treat frames louder than -36 dBFS or within 22 dB of active speech as silence.
        let silenceCeiling = min(-36.0, min(speechLevelDB - 22.0, noiseFloorDB + strength.thresholdMarginDB))
        let isBelowThreshold = db < silenceCeiling

        if !isBelowThreshold {
            consecutiveSilentFrames = 0
            speechHangFramesRemaining = speechHangFrames
            return 1.0
        }

        if speechHangFramesRemaining > 0 {
            speechHangFramesRemaining -= 1
            return 1.0
        }

        consecutiveSilentFrames += 1
        guard consecutiveSilentFrames > minimumSilenceFrames else {
            return 1.0
        }

        // Smooth ramp over the first 4 silent frames to avoid abrupt tempo jumps.
        let ramp = min(1.0, Double(consecutiveSilentFrames - minimumSilenceFrames) / 4.0)
        let target = strength.silenceCompressionFactor
        return 1.0 + (target - 1.0) * ramp
    }

    static func frameRMS(_ samples: UnsafePointer<Float>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(count))
        return rms
    }
}

/// Real-time loudness normalizer targeting -14 LUFS (ITU-R BS.1770-4) used when no pre-measured
/// integrated loudness is available yet: 45 Hz rumble high-pass, smooth gated AGC, and 5 ms lookahead limiter.
struct VoiceBoostProcessor: Sendable {
    let sampleRate: Double
    let targetLUFS: Float
    let maxBoostDB: Float
    let maxCutDB: Float

    private var hpfL: BiquadFilter
    private var hpfR: BiquadFilter
    private var kPreL: BiquadFilter
    private var kPreR: BiquadFilter
    private var kRlbL: BiquadFilter
    private var kRlbR: BiquadFilter
    private let limiter: LookaheadLimiter

    private var smoothedMeanSquare: Float = 0.004 // ~ -24 LUFS initial guess
    private var currentGainDB: Float = 0

    init(
        sampleRate: Double = TimelineMapper.standard.sampleRateHz,
        targetLUFS: Float = -14.0,
        maxBoostDB: Float = 16.0,
        maxCutDB: Float = -12.0
    ) {
        self.sampleRate = sampleRate
        self.targetLUFS = targetLUFS
        self.maxBoostDB = maxBoostDB
        self.maxCutDB = maxCutDB
        self.hpfL = .highPass(frequency: 45.0, sampleRate: sampleRate)
        self.hpfR = .highPass(frequency: 45.0, sampleRate: sampleRate)
        self.kPreL = .bs1770PreFilter(sampleRate: sampleRate)
        self.kPreR = .bs1770PreFilter(sampleRate: sampleRate)
        self.kRlbL = .bs1770RLBFilter(sampleRate: sampleRate)
        self.kRlbR = .bs1770RLBFilter(sampleRate: sampleRate)
        self.limiter = LookaheadLimiter(sampleRate: sampleRate)
    }

    mutating func reset() {
        hpfL.reset(); hpfR.reset()
        kPreL.reset(); kPreR.reset()
        kRlbL.reset(); kRlbR.reset()
        limiter.reset()
        smoothedMeanSquare = 0.004
        currentGainDB = 0
    }

    var estimatedLUFS: Float {
        -0.691 + 10.0 * log10(max(smoothedMeanSquare, 1e-8))
    }

    var appliedGainDB: Float { currentGainDB }

    /// Processes stereo (or mono when `right == nil`) PCM float buffers in place with zero allocations.
    mutating func processInPlace(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>?, frameCount: Int) {
        guard frameCount > 0 else { return }

        var blockEnergy: Float = 0
        for i in 0..<frameCount {
            let l = hpfL.process(left[i])
            left[i] = l
            let kl = kRlbL.process(kPreL.process(l))
            if let right {
                let r = hpfR.process(right[i])
                right[i] = r
                let kr = kRlbR.process(kPreR.process(r))
                blockEnergy += kl * kl + kr * kr
            } else {
                blockEnergy += kl * kl
            }
        }
        let meanSquare = blockEnergy / Float(frameCount)
        let blockLUFS = -0.691 + 10.0 * log10(max(meanSquare, 1e-8))

        if blockLUFS > -48.0 {
            let blockSeconds = Float(frameCount) / Float(sampleRate)
            let alpha = 1.0 - exp(-blockSeconds / 0.85)
            smoothedMeanSquare = smoothedMeanSquare * (1.0 - alpha) + meanSquare * alpha
        }

        let desiredGainDB = max(maxCutDB, min(maxBoostDB, targetLUFS - estimatedLUFS))
        let blockSeconds = Float(frameCount) / Float(sampleRate)
        let tau: Float = desiredGainDB < currentGainDB ? 0.35 : 1.2
        let gainAlpha = 1.0 - exp(-blockSeconds / tau)
        let startGainLinear = pow(10.0, currentGainDB / 20.0)
        currentGainDB = currentGainDB + (desiredGainDB - currentGainDB) * gainAlpha
        let endGainLinear = pow(10.0, currentGainDB / 20.0)
        let gainStep = (endGainLinear - startGainLinear) / Float(frameCount)

        var gain = startGainLinear
        for i in 0..<frameCount {
            let inL = left[i] * gain
            let inR = (right?[i] ?? 0) * gain
            let (outL, outR) = limiter.processSample(left: inL, right: inR)
            left[i] = outL
            if let right {
                right[i] = outR
            }
            gain += gainStep
        }
    }
}
