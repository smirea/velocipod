import Foundation

/// Streaming ITU-R BS.1770-4 integrated loudness meter (400 ms blocks, 75% overlap, -70 LUFS absolute gate,
/// -10 LU relative gate). Block energies go into a 0.01 LU histogram, so memory stays constant for 60-hour books.
struct IntegratedLoudnessMeter: Sendable {
    private static let histogramFloorLUFS = -70.0
    private static let binsPerLU = 100.0
    private static let binCount = 8_000

    let sampleRate: Double
    private let subBlockFrames: Int
    private var preL: BiquadFilter
    private var preR: BiquadFilter
    private var rlbL: BiquadFilter
    private var rlbR: BiquadFilter
    private var subBlockSum: Double = 0
    private var subBlockFill = 0
    private var recentSubBlocks = SIMD4<Double>()
    private var subBlocksSeen = 0
    private var counts: [Int]
    private var energies: [Double]

    init(sampleRate: Double = TimelineMapper.standard.sampleRateHz) {
        self.sampleRate = sampleRate
        subBlockFrames = max(1, Int((sampleRate * 0.1).rounded()))
        preL = .bs1770PreFilter(sampleRate: sampleRate)
        preR = .bs1770PreFilter(sampleRate: sampleRate)
        rlbL = .bs1770RLBFilter(sampleRate: sampleRate)
        rlbR = .bs1770RLBFilter(sampleRate: sampleRate)
        counts = Array(repeating: 0, count: Self.binCount)
        energies = Array(repeating: 0, count: Self.binCount)
    }

    /// Pass `right: nil` for genuinely mono content.
    mutating func process(left: UnsafePointer<Float>, right: UnsafePointer<Float>?, frameCount: Int) {
        for i in 0..<frameCount {
            let kl = Double(rlbL.process(preL.process(left[i])))
            var energy = kl * kl
            if let right {
                let kr = Double(rlbR.process(preR.process(right[i])))
                energy += kr * kr
            }
            subBlockSum += energy
            subBlockFill += 1
            if subBlockFill == subBlockFrames {
                finishSubBlock()
            }
        }
    }

    var integratedLUFS: Double? {
        var count = 0
        var energy = 0.0
        for i in 0..<Self.binCount where counts[i] > 0 {
            count += counts[i]
            energy += energies[i]
        }
        guard count > 0 else { return nil }
        let relativeGate = Self.loudness(energy / Double(count)) - 10
        let gateBin = max(0, Int(((relativeGate - Self.histogramFloorLUFS) * Self.binsPerLU).rounded(.up)))
        var gatedCount = 0
        var gatedEnergy = 0.0
        for i in min(gateBin, Self.binCount)..<Self.binCount where counts[i] > 0 {
            gatedCount += counts[i]
            gatedEnergy += energies[i]
        }
        guard gatedCount > 0 else { return nil }
        return Self.loudness(gatedEnergy / Double(gatedCount))
    }

    private mutating func finishSubBlock() {
        recentSubBlocks[subBlocksSeen % 4] = subBlockSum / Double(subBlockFrames)
        subBlocksSeen += 1
        subBlockSum = 0
        subBlockFill = 0
        guard subBlocksSeen >= 4 else { return }
        let blockEnergy = recentSubBlocks.sum() / 4
        let lufs = Self.loudness(blockEnergy)
        guard lufs > Self.histogramFloorLUFS else { return }
        let bin = min(Self.binCount - 1, Int(((lufs - Self.histogramFloorLUFS) * Self.binsPerLU).rounded(.down)))
        counts[bin] += 1
        energies[bin] += blockEnergy
    }

    private static func loudness(_ meanSquare: Double) -> Double {
        -0.691 + 10 * log10(max(meanSquare, 1e-12))
    }
}
