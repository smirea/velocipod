import Foundation
import Synchronization

/// Producer side of the playback pipeline, confined to one high-priority serial queue:
/// decode (`AudioByteSource`) → skip-segment jumps with a 15 ms equal-power crossfade → `SmartSpeedProcessor`
/// → `StaticLUFSVoiceBoost` → `SPSCRingBuffer` (tagged with the source range of every block).
///
/// Work runs as a chain of short steps on the queue, so commands (load, seek, reconfigure) interleave between
/// steps without locks. Values the main actor reads are published through atomics.
final class PlaybackProducer: @unchecked Sendable {
    struct Item: Sendable {
        let source: any AudioByteSource
        let lengthFrames: Int64
        let segments: [SkipSegment]
        let measuredLUFS: Double?
        let config: EffectivePlaybackConfig
    }

    private struct ResolvedSegment {
        let segment: SkipSegment
        let startFrame: Int64
        let endFrame: Int64
        let bypassKey: Int
    }

    private let queue = DispatchQueue(label: "com.stefan.velocipod.audio-producer", qos: .userInteractive)
    private let ring: SPSCRingBuffer
    private let mapper = TimelineMapper.standard
    private let chunkFrames = 4096
    private let skipFadeFrames: Int
    private let adSkipFadeFrames: Int
    private let seekFadeInFrames: Int
    private let skipEndTolerance: Int64
    private let onError: @Sendable (String) -> Void

    // Queue-confined state.
    private var item: Item?
    private var segments: [ResolvedSegment] = []
    private var bypassedStarts: Set<Int> = []
    private var sourceFrame: Int64 = 0
    private let smartSpeed = SmartSpeedProcessor()
    private var voiceBoost: StaticLUFSVoiceBoost?
    private var reachedEOF = false
    private var failed = false
    private var stepScheduled = false
    private var emittedSinceFlush = false
    private var fadeInDone = 0
    private let scratchLeft: UnsafeMutablePointer<Float>
    private let scratchRight: UnsafeMutablePointer<Float>
    private let fadeLeft: UnsafeMutablePointer<Float>
    private let fadeRight: UnsafeMutablePointer<Float>
    private let emitLeft: UnsafeMutablePointer<Float>
    private let emitRight: UnsafeMutablePointer<Float>

    // Published to the main actor.
    private let playing = Atomic<Bool>(false)
    private let gainBits = Atomic<UInt32>(0)
    private let eofOutputIndex = Atomic<Int>(-1)
    private let pendingSkips = Mutex<[(outputIndex: Int, segment: SkipSegment)]>([])

    init(ring: SPSCRingBuffer, onError: @escaping @Sendable (String) -> Void) {
        self.ring = ring
        self.onError = onError
        let timeline = TimelineMapper.standard
        skipFadeFrames = Int((timeline.sampleRateHz * 0.015).rounded())
        adSkipFadeFrames = Int((timeline.sampleRateHz * 0.035).rounded())
        seekFadeInFrames = Int((timeline.sampleRateHz * 0.005).rounded())
        skipEndTolerance = timeline.frames(forSeconds: 0.15)
        let maxFade = max(skipFadeFrames, adSkipFadeFrames)
        let scratchCapacity = max(4096, maxFade) + 2048
        scratchLeft = .allocate(capacity: scratchCapacity)
        scratchRight = .allocate(capacity: scratchCapacity)
        fadeLeft = .allocate(capacity: maxFade)
        fadeRight = .allocate(capacity: maxFade)
        emitLeft = .allocate(capacity: scratchCapacity)
        emitRight = .allocate(capacity: scratchCapacity)
    }

    deinit {
        scratchLeft.deallocate()
        scratchRight.deallocate()
        fadeLeft.deallocate()
        fadeRight.deallocate()
        emitLeft.deallocate()
        emitRight.deallocate()
    }

    // MARK: Main-actor readers

    var voiceBoostGainDB: Float { Float(bitPattern: gainBits.load(ordering: .relaxed)) }

    /// Ring write index at which the stream ended, once the source hit EOF.
    var endOfStreamOutputIndex: Int? {
        let index = eofOutputIndex.load(ordering: .acquiring)
        return index >= 0 ? index : nil
    }

    /// Segments whose crossfade the consumer has started playing.
    func takeDueSkips(consumedFrames: Int) -> [SkipSegment] {
        pendingSkips.withLock { pending in
            let due = pending.filter { $0.outputIndex <= consumedFrames }.map(\.segment)
            pending.removeAll { $0.outputIndex <= consumedFrames }
            return due
        }
    }

    // MARK: Commands

    func load(_ item: Item, startFrame: Int64, flushToken: Int) {
        queue.async { [self] in
            self.item = item
            segments = item.segments.filter(\.enabled).map(resolve)
            bypassedStarts = []
            smartSpeed.strength = item.config.smartSpeed
            voiceBoost = item.config.voiceBoost ? StaticLUFSVoiceBoost(measuredLUFS: item.measuredLUFS) : nil
            gainBits.store(voiceBoost?.appliedGainDB.bitPattern ?? 0, ordering: .relaxed)
            failed = false
            restart(at: startFrame, flushToken: flushToken)
        }
    }

    func seek(to frame: Int64, bypassSkipAtTarget: Bool, flushToken: Int) {
        queue.async { [self] in
            guard item != nil else { return }
            if bypassSkipAtTarget {
                for resolved in segments where frame >= resolved.startFrame && frame < resolved.endFrame {
                    bypassedStarts.insert(resolved.bypassKey)
                }
            }
            restart(at: frame, flushToken: flushToken)
        }
    }

    /// Applies new Smart Speed / Voice Boost / skip settings and restarts production at `frame`.
    func reconfigure(config: EffectivePlaybackConfig, segments newSegments: [SkipSegment], at frame: Int64, flushToken: Int) {
        queue.async { [self] in
            guard let current = item else { return }
            item = Item(
                source: current.source,
                lengthFrames: current.lengthFrames,
                segments: newSegments,
                measuredLUFS: current.measuredLUFS,
                config: config
            )
            segments = newSegments.filter(\.enabled).map(resolve)
            smartSpeed.strength = config.smartSpeed
            if config.voiceBoost != current.config.voiceBoost {
                voiceBoost = config.voiceBoost ? StaticLUFSVoiceBoost(measuredLUFS: current.measuredLUFS) : nil
                gainBits.store(voiceBoost?.appliedGainDB.bitPattern ?? 0, ordering: .relaxed)
            }
            restart(at: frame, flushToken: flushToken)
        }
    }

    func setPlaying(_ isPlaying: Bool) {
        playing.store(isPlaying, ordering: .relaxed)
        guard isPlaying else { return }
        queue.async { [self] in scheduleStep(after: 0) }
    }

    func unload() {
        playing.store(false, ordering: .relaxed)
        queue.async { [self] in
            item = nil
            segments = []
            reachedEOF = false
            ring.clearEndOfStream()
            eofOutputIndex.store(-1, ordering: .releasing)
            pendingSkips.withLock { $0.removeAll() }
        }
    }

    // MARK: Production

    private func resolve(_ segment: SkipSegment) -> ResolvedSegment {
        ResolvedSegment(
            segment: segment,
            startFrame: mapper.frames(forSeconds: segment.startSeconds),
            endFrame: mapper.frames(forSeconds: segment.endSeconds),
            bypassKey: Int(segment.startSeconds.rounded())
        )
    }

    private func restart(at frame: Int64, flushToken: Int) {
        guard let item else { return }
        sourceFrame = mapper.clamp(frame, lengthFrames: item.lengthFrames)
        smartSpeed.reset()
        reachedEOF = false
        emittedSinceFlush = false
        fadeInDone = 0
        failed = false
        eofOutputIndex.store(-1, ordering: .releasing)
        pendingSkips.withLock { $0.removeAll() }
        do {
            try item.source.seek(toFrame: sourceFrame)
        } catch {
            fail(error)
        }
        ring.requestFlush(token: flushToken, positionFrame: sourceFrame)
        scheduleStep(after: 0)
    }

    private func scheduleStep(after delay: TimeInterval) {
        guard !stepScheduled, item != nil, !reachedEOF, !failed else { return }
        stepScheduled = true
        if delay > 0 {
            queue.asyncAfter(deadline: .now() + delay) { [self] in step() }
        } else {
            queue.async { [self] in step() }
        }
    }

    private func step() {
        stepScheduled = false
        guard let item, !reachedEOF, !failed else { return }
        let headroom = chunkFrames
            + smartSpeed.analysisFrameCount * (smartSpeed.lookaheadFrameCount + 1)
            + max(skipFadeFrames, adSkipFadeFrames)
        for _ in 0..<8 {
            guard ring.writableFrames >= headroom, ring.writableTags >= 32 else {
                // Full: keep polling while the consumer drains it; when paused, idle until `setPlaying(true)`.
                if playing.load(ordering: .relaxed) { scheduleStep(after: 0.005) }
                return
            }
            do {
                try produceChunk(item)
            } catch {
                fail(error)
                return
            }
            if reachedEOF { return }
        }
        scheduleStep(after: 0)
    }

    private func produceChunk(_ item: Item) throws {
        if let skip = activeSkip(at: sourceFrame) {
            try performSkip(skip, item: item)
            return
        }
        var limit = chunkFrames
        if let nextStart = nextSkipStart(after: sourceFrame) {
            limit = Int(min(Int64(limit), nextStart - sourceFrame))
        }
        let n = try item.source.read(left: scratchLeft, right: scratchRight, maxFrames: limit)
        guard n > 0 else {
            finishStream()
            return
        }
        feedSmartSpeed(frameCount: n, sourceStart: sourceFrame)
        sourceFrame += Int64(n)
    }

    private func activeSkip(at frame: Int64) -> ResolvedSegment? {
        segments.first { resolved in
            !bypassedStarts.contains(resolved.bypassKey)
                && frame >= resolved.startFrame
                && frame < resolved.endFrame - skipEndTolerance
        }
    }

    private func nextSkipStart(after frame: Int64) -> Int64? {
        segments
            .filter { !bypassedStarts.contains($0.bypassKey) && $0.startFrame > frame && $0.endFrame - skipEndTolerance > $0.startFrame }
            .map(\.startFrame)
            .min()
    }

    private func performSkip(_ skip: ResolvedSegment, item: Item) throws {
        pendingSkips.withLock { $0.append((ring.writtenFrames, skip.segment)) }
        let skipsToEnd = skip.endFrame >= item.lengthFrames - skipEndTolerance

        guard emittedSinceFlush else {
            // Nothing audible yet (load or seek landed inside the segment): jump without a crossfade.
            if skipsToEnd {
                finishStream()
                return
            }
            sourceFrame = skip.endFrame
            try item.source.seek(toFrame: sourceFrame)
            return
        }

        let fadeFrames = (skip.segment.kind == .ad || skip.segment.kind == .sponsor) ? adSkipFadeFrames : skipFadeFrames
        let outgoing = try item.source.read(left: fadeLeft, right: fadeRight, maxFrames: fadeFrames)
        if skipsToEnd || outgoing == 0 {
            EqualPowerCrossfade.fadeOut(fadeLeft, frameCount: outgoing)
            EqualPowerCrossfade.fadeOut(fadeRight, frameCount: outgoing)
            scratchLeft.update(from: fadeLeft, count: outgoing)
            scratchRight.update(from: fadeRight, count: outgoing)
            feedSmartSpeed(frameCount: outgoing, sourceStart: sourceFrame)
            finishStream()
            return
        }
        (fadeLeft + outgoing).update(repeating: 0, count: fadeFrames - outgoing)
        (fadeRight + outgoing).update(repeating: 0, count: fadeFrames - outgoing)

        try item.source.seek(toFrame: skip.endFrame)
        let incoming = try item.source.read(left: scratchLeft, right: scratchRight, maxFrames: fadeFrames)
        guard incoming > 0 else {
            EqualPowerCrossfade.fadeOut(fadeLeft, frameCount: fadeFrames)
            EqualPowerCrossfade.fadeOut(fadeRight, frameCount: fadeFrames)
            scratchLeft.update(from: fadeLeft, count: fadeFrames)
            scratchRight.update(from: fadeRight, count: fadeFrames)
            feedSmartSpeed(frameCount: fadeFrames, sourceStart: skip.startFrame)
            finishStream()
            return
        }
        EqualPowerCrossfade.mix(outgoing: fadeLeft, into: scratchLeft, frameCount: incoming)
        EqualPowerCrossfade.mix(outgoing: fadeRight, into: scratchRight, frameCount: incoming)
        feedSmartSpeed(frameCount: incoming, sourceStart: skip.endFrame)
        sourceFrame = skip.endFrame + Int64(incoming)
    }

    private func feedSmartSpeed(frameCount: Int, sourceStart: Int64) {
        guard frameCount > 0 else { return }
        smartSpeed.process(left: scratchLeft, right: scratchRight, frameCount: frameCount, sourceStartFrame: sourceStart) { output in
            emit(output)
        }
    }

    private func finishStream() {
        smartSpeed.drain { output in emit(output) }
        reachedEOF = true
        ring.markEndOfStream()
        eofOutputIndex.store(ring.writtenFrames, ordering: .releasing)
    }

    private func emit(_ output: SmartSpeedOutput) {
        let count = output.frameCount
        guard count > 0 else { return }
        emitLeft.update(from: output.left, count: count)
        emitRight.update(from: output.right, count: count)
        if fadeInDone < seekFadeInFrames {
            EqualPowerCrossfade.fadeIn(emitLeft, frameCount: count, offset: fadeInDone, totalFrames: seekFadeInFrames)
            EqualPowerCrossfade.fadeIn(emitRight, frameCount: count, offset: fadeInDone, totalFrames: seekFadeInFrames)
            fadeInDone += count
        }
        if voiceBoost != nil {
            voiceBoost?.processInPlace(left: emitLeft, right: emitRight, frameCount: count)
            gainBits.store(voiceBoost?.appliedGainDB.bitPattern ?? 0, ordering: .relaxed)
        }
        ring.write(left: emitLeft, right: emitRight, frameCount: count, sourceStart: output.sourceStartFrame, sourceEnd: output.sourceEndFrame)
        emittedSinceFlush = true
    }

    private func fail(_ error: Error) {
        failed = true
        onError(error.localizedDescription)
    }
}
