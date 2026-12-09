import Foundation
import Testing
@testable import Core

@Suite("Audio DSP")
struct DSPTests {
    @Test("Timeline math stays frame-exact for a 65-hour book far past UInt32.max frames")
    func timelineHandlesVeryLongBooks() {
        let mapper = TimelineMapper.standard
        let sixtyFiveHours = 65.0 * 3600.0
        let frames = mapper.frames(forSeconds: sixtyFiveHours)
        #expect(frames == 11_232_000_000)
        #expect(frames > Int64(UInt32.max))
        #expect(mapper.seconds(forFrames: frames) == sixtyFiveHours)

        let nearEnd: Int64 = 11_231_999_999
        #expect(mapper.frames(forSeconds: mapper.seconds(forFrames: nearEnd)) == nearEnd)
        #expect(mapper.frames(forSeconds: -3) == 0)
        #expect(mapper.frames(forSeconds: .nan) == 0)
    }

    @Test("Smart Speed shortens pauses, keeps the source clock exact, and leaves continuous speech alone")
    func smartSpeedCompressesOnlyPauses() {
        let withPauses = Signal.speech(pattern: [(2.0, true), (1.0, false), (2.0, true), (1.0, false), (2.0, true), (1.0, false)])
        let paused = Self.runSmartSpeed(withPauses, strength: .normal)
        #expect(paused.outputFrames < withPauses.count * 9 / 10)
        #expect(paused.savedFrames > 0)
        #expect(Int64(paused.outputFrames) + paused.savedFrames == Int64(withPauses.count))
        #expect(paused.sourceRangesContiguous)
        #expect(paused.lastSourceEnd == Int64(withPauses.count))

        let continuous = Signal.speech(pattern: [(8.0, true)])
        let speech = Self.runSmartSpeed(continuous, strength: .normal)
        #expect(Double(speech.outputFrames) / Double(continuous.count) > 0.99)
    }

    @Test("Smart Speed never lets continuous speech lift the silence floor into quiet speakers or bypass off mode")
    func smartSpeedProtectsQuietSpeakersAfterBanter() {
        var analyzer = SmartSpeedAnalyzer()
        for _ in 0..<(50 * 30) {
            _ = analyzer.analyze(rms: 0.125, strength: .normal) // 30s of continuous -18 dBFS speech
        }
        #expect(analyzer.noiseFloorDB <= -42.0)
        let quietCompressed = (0..<100).filter { _ in analyzer.analyze(rms: 0.0316, strength: .normal) > 1.0 }
        #expect(quietCompressed.isEmpty)

        let signal = Signal.tone(amplitude: 0.2, seconds: 0.5)
        let offProc = SmartSpeedProcessor(strength: .off)
        var out: [Float] = []
        signal.left.withUnsafeBufferPointer { l in
            signal.right.withUnsafeBufferPointer { r in
                offProc.process(left: l.baseAddress!, right: r.baseAddress!, frameCount: signal.count, sourceStartFrame: 0) { block in
                    out.append(contentsOf: UnsafeBufferPointer(start: block.left, count: block.frameCount))
                }
            }
        }
        offProc.drain { block in
            out.append(contentsOf: UnsafeBufferPointer(start: block.left, count: block.frameCount))
        }
        #expect(out == signal.left)
    }

    @Test("WSOLA passes 1.0x audio through bit-identically and switches playback rates smoothly across 0.75x to 2.5x")
    func wsolaPassthroughAndRateTransitions() {
        let signal = Signal.tone(amplitude: 0.25, seconds: 2.0, frequency: 300)
        let passthrough = Self.runWSOLA(signal) { _ in 1.0 }
        #expect(passthrough.left == signal.left)
        #expect(passthrough.right == signal.right)

        let fast = Self.runWSOLA(signal) { _ in 1.5 }
        let ratio = Double(signal.count) / Double(fast.count)
        #expect(abs(ratio - 1.5) < 0.05)

        let oneSecond = Signal.tone(amplitude: 0.25, seconds: 1.0, frequency: 300)
        let slow = Self.runWSOLA(oneSecond) { _ in 0.5 }
        let slowRatio = Double(oneSecond.count) / Double(slow.count)
        #expect(abs(slowRatio - 0.5) < 0.03)

        let refMaxStep = zip(signal.left, signal.left.dropFirst()).map { abs($1 - $0) }.max() ?? 0
        let swept = Self.runWSOLA(signal) { chunk in
            switch chunk / 30 {
            case 0: 1.0
            case 1: 1.25
            case 2: 1.5
            case 3: 2.5
            case 4: 1.0
            default: 0.75
            }
        }
        let sweptMaxStep = zip(swept.left, swept.left.dropFirst()).map { abs($1 - $0) }.max() ?? 0
        #expect(sweptMaxStep <= refMaxStep * 1.5)
    }

    @Test("Lookahead Voice Boost enforces the -1 dBFS ceiling on sudden plosives without hard-clipping transients")
    func lookaheadLimiterAvoidsHardClippingPlosives() {
        let sr = Signal.sampleRate
        var left = [Float](repeating: 0, count: Int(sr))
        for i in 0..<left.count {
            let t = Double(i) / sr
            let phase = t.truncatingRemainder(dividingBy: 0.1)
            let env = (phase >= 0.04 && phase < 0.055) ? (0.06 + 1.52 * sin(Double.pi * (phase - 0.04) / 0.015)) : 0.06
            left[i] = Float(env * sin(2 * Double.pi * 300.0 * t))
        }
        var right = left
        let refKink = Self.maxSecondDifference(left)

        var boost = StaticLUFSVoiceBoost(sampleRate: sr, measuredLUFS: StaticLUFSVoiceBoost.defaultTargetLUFS)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                boost.processInPlace(left: l.baseAddress!, right: r.baseAddress!, frameCount: l.count)
            }
        }
        let peak = left.map(abs).max() ?? 0
        #expect(peak <= 0.892)
        #expect(Self.maxSecondDifference(left) <= refKink * 1.5)
    }

    @Test("Measured-loudness Voice Boost brings quiet and loud audio toward -14 LUFS without clipping")
    func voiceBoostNormalizesTowardTarget() {
        for inputLUFS in [-26.0, -6.0] {
            var signal = Signal.tone(amplitude: Float(pow(10, inputLUFS / 20)), seconds: 4)
            let measured = Signal.loudness(signal)
            #expect(abs(measured - inputLUFS) < 1)

            var boost = StaticLUFSVoiceBoost(measuredLUFS: measured)
            signal.left.withUnsafeMutableBufferPointer { l in
                signal.right.withUnsafeMutableBufferPointer { r in
                    boost.processInPlace(left: l.baseAddress!, right: r.baseAddress!, frameCount: l.count)
                }
            }
            #expect(abs(Signal.loudness(signal) - StaticLUFSVoiceBoost.defaultTargetLUFS) < 1)
            #expect(signal.peak < 1)
        }
    }

    @Test("Ring buffer preserves stereo samples and source-frame tags across wraparound and flushes")
    func ringBufferPreservesSamplesAndTags() {
        let ring = SPSCRingBuffer(capacityFrames: 8, tagCapacity: 4)
        var outL = [Float](repeating: 0, count: 8)
        var outR = [Float](repeating: 0, count: 8)
        func write(_ values: [Float], source: Range<Int64>) -> Bool {
            let negated = values.map { -$0 }
            return ring.write(left: values, right: negated, frameCount: values.count, sourceStart: source.lowerBound, sourceEnd: source.upperBound)
        }
        func read(_ count: Int) -> Int {
            ring.read(left: &outL, right: &outR, frameCount: count)
        }

        #expect(write([1, 2, 3, 4, 5, 6], source: 100..<106))
        #expect(read(4) == 4)
        #expect(outL[0..<4] == [1, 2, 3, 4])
        #expect(outR[0..<4] == [-1, -2, -3, -4])
        #expect(ring.currentSourceFrame == 104)

        // 5 output frames stand for 10 source frames (compressed pause) and wrap past the end of storage.
        #expect(!write([0, 0, 0, 0, 0, 0, 0], source: 0..<7))
        #expect(write([7, 8, 9, 10, 11], source: 500..<510))
        #expect(read(8) == 7)
        #expect(outL[0..<7] == [5, 6, 7, 8, 9, 10, 11])
        #expect(outR[0..<7] == [-5, -6, -7, -8, -9, -10, -11])
        #expect(ring.currentSourceFrame == 510)

        let underrunsBefore = ring.underrunFrameCount
        #expect(read(3) == 0)
        #expect(ring.underrunFrameCount == underrunsBefore + 3)

        #expect(write([12, 13, 14], source: 900..<903))
        ring.requestFlush(token: 7, positionFrame: 2_000)
        #expect(write([15, 16], source: 2_000..<2_002))
        // `applyFlush: false` refuses to pull across a pending flush until `consumePendingFlush()` runs.
        #expect(ring.read(left: &outL, right: &outR, frameCount: 8, applyFlush: false) == 0)
        #expect(ring.handledFlushToken == 0)
        #expect(ring.consumePendingFlush())
        #expect(ring.read(left: &outL, right: &outR, frameCount: 8, applyFlush: false) == 2)
        #expect(outL[0..<2] == [15, 16])
        #expect(ring.handledFlushToken == 7)
        #expect(ring.currentSourceFrame == 2_002)
    }

    private struct SmartSpeedRun {
        var outputFrames = 0
        var savedFrames: Int64 = 0
        var sourceRangesContiguous = true
        var lastSourceEnd: Int64 = 0
    }

    private static func runSmartSpeed(_ signal: Signal, strength: SmartSpeedAnalyzer.Strength) -> SmartSpeedRun {
        let processor = SmartSpeedProcessor(strength: strength)
        var run = SmartSpeedRun()
        let emit: (SmartSpeedOutput) -> Void = { out in
            run.outputFrames += out.frameCount
            if out.sourceStartFrame != run.lastSourceEnd { run.sourceRangesContiguous = false }
            run.lastSourceEnd = out.sourceEndFrame
        }
        let chunk = 4096
        var offset = 0
        signal.left.withUnsafeBufferPointer { l in
            signal.right.withUnsafeBufferPointer { r in
                while offset < signal.count {
                    let n = min(chunk, signal.count - offset)
                    processor.process(
                        left: l.baseAddress! + offset,
                        right: r.baseAddress! + offset,
                        frameCount: n,
                        sourceStartFrame: Int64(offset),
                        emit: emit
                    )
                    offset += n
                }
            }
        }
        processor.drain(emit: emit)
        run.savedFrames = processor.savedSourceFrames
        return run
    }

    private static func runWSOLA(_ signal: Signal, rateForChunk: (Int) -> Float) -> Signal {
        let stretcher = WSOLATimeStretcher(sampleRate: Signal.sampleRate)
        var readPos = 0
        var outL: [Float] = []
        var outR: [Float] = []
        var bufL = [Float](repeating: 0, count: 512)
        var bufR = [Float](repeating: 0, count: 512)
        var chunkIndex = 0
        while true {
            let rate = rateForChunk(chunkIndex)
            let produced = bufL.withUnsafeMutableBufferPointer { lp in
                bufR.withUnsafeMutableBufferPointer { rp in
                    stretcher.render(
                        left: lp.baseAddress!,
                        right: rp.baseAddress!,
                        frameCount: 512,
                        rate: rate,
                        isEndOfStream: { readPos >= signal.count }
                    ) { dstL, dstR, maxF in
                        let avail = min(maxF, signal.count - readPos)
                        guard avail > 0 else { return 0 }
                        signal.left.withUnsafeBufferPointer { dstL.update(from: $0.baseAddress! + readPos, count: avail) }
                        signal.right.withUnsafeBufferPointer { dstR.update(from: $0.baseAddress! + readPos, count: avail) }
                        readPos += avail
                        return avail
                    }
                }
            }
            if produced == 0 {
                #expect(!stretcher.hasPendingAudio)
                break
            }
            outL.append(contentsOf: bufL[0..<produced])
            outR.append(contentsOf: bufR[0..<produced])
            chunkIndex += 1
        }
        return Signal(left: outL, right: outR)
    }

    private static func maxSecondDifference(_ samples: [Float]) -> Float {
        guard samples.count >= 3 else { return 0 }
        var maxVal: Float = 0
        for i in 1..<(samples.count - 1) {
            maxVal = max(maxVal, abs(samples[i + 1] - 2 * samples[i] + samples[i - 1]))
        }
        return maxVal
    }
}

private struct Signal {
    static let sampleRate = TimelineMapper.standard.sampleRateHz

    var left: [Float]
    var right: [Float]
    var count: Int { left.count }
    var peak: Float { max(left.map(abs).max() ?? 0, right.map(abs).max() ?? 0) }

    static func tone(amplitude: Float, seconds: Double, frequency: Double = 1_000) -> Signal {
        let samples = (0..<Int(seconds * sampleRate)).map { i in
            amplitude * Float(sin(2 * Double.pi * frequency * Double(i) / sampleRate))
        }
        return Signal(left: samples, right: samples)
    }

    /// Voiced segments are harmonic tones whose level jumps every 60 ms like syllables; pauses are -66 dBFS noise.
    static func speech(pattern: [(seconds: Double, voiced: Bool)]) -> Signal {
        var rng = LCG(seed: 0x5EED)
        var samples: [Float] = []
        for (seconds, voiced) in pattern {
            let count = Int(seconds * sampleRate)
            let syllable = Int(0.060 * sampleRate)
            var level: Float = 0.5
            for i in 0..<count {
                if voiced {
                    if i % syllable == 0 { level = 0.25 + 0.65 * rng.nextUnit() }
                    let t = Double(i) / sampleRate
                    let wave = sin(2 * Double.pi * 180 * t) + 0.5 * sin(2 * Double.pi * 540 * t) + 0.25 * sin(2 * Double.pi * 1_260 * t)
                    samples.append(level * 0.4 * Float(wave))
                } else {
                    samples.append(0.0005 * (rng.nextUnit() * 2 - 1))
                }
            }
        }
        return Signal(left: samples, right: samples)
    }

    static func loudness(_ signal: Signal) -> Double {
        var meter = IntegratedLoudnessMeter(sampleRate: sampleRate)
        signal.left.withUnsafeBufferPointer { l in
            signal.right.withUnsafeBufferPointer { r in
                meter.process(left: l.baseAddress!, right: r.baseAddress!, frameCount: l.count)
            }
        }
        return meter.integratedLUFS ?? -.infinity
    }
}

private struct LCG {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func nextUnit() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Float(state >> 40) / Float(1 << 24)
    }
}
