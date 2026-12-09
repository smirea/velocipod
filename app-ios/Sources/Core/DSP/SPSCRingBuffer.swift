import Synchronization

/// Lock-free single-producer / single-consumer ring of non-interleaved stereo Float32 PCM.
///
/// Every written block carries a tag mapping its output frames to the `Int64` source range it was produced from,
/// so the consumer can report the exact source position even when Smart Speed has removed frames.
///
/// Threading contract:
/// - Producer thread only: `write`, `requestFlush`, `writableFrames`, `writableTags`, `writtenFrames`.
/// - Real-time consumer only: `read`. It never allocates, locks or touches reference counts.
/// - Any thread: `currentSourceFrame`, `consumedFrames`, `handledFlushToken`, `underrunFrameCount`.
///
/// Flushing is requested by the producer and applied by the consumer at the start of its next `read`, because
/// only the consumer may move the read index. The request is published through a seqlock so the consumer never
/// applies a half-written request.
final class SPSCRingBuffer: @unchecked Sendable {
    struct Tag {
        var outputStart: Int
        var frameCount: Int
        var sourceStart: Int64
        var sourceEnd: Int64
    }

    let capacity: Int
    let tagCapacity: Int
    private let frameMask: Int
    private let tagMask: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let tags: UnsafeMutablePointer<Tag>

    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)
    private let tagWriteIndex = Atomic<Int>(0)
    private let tagReadIndex = Atomic<Int>(0)
    private let position = Atomic<Int64>(0)
    private let underruns = Atomic<Int>(0)
    private let compressedFrames = Atomic<Int64>(0)

    private let flushSequence = Atomic<Int>(0)
    private let flushToken = Atomic<Int>(0)
    private let flushReadTarget = Atomic<Int>(0)
    private let flushTagTarget = Atomic<Int>(0)
    private let flushPosition = Atomic<Int64>(0)
    private let appliedFlushSequence = Atomic<Int>(0)
    private let appliedFlushToken = Atomic<Int>(0)
    private let eofOutputIndex = Atomic<Int>(-1)

    init(capacityFrames: Int, tagCapacity: Int) {
        precondition(capacityFrames > 0 && capacityFrames & (capacityFrames - 1) == 0, "capacity must be a power of two")
        precondition(tagCapacity > 0 && tagCapacity & (tagCapacity - 1) == 0, "tag capacity must be a power of two")
        capacity = capacityFrames
        self.tagCapacity = tagCapacity
        frameMask = capacityFrames - 1
        tagMask = tagCapacity - 1
        left = .allocate(capacity: capacityFrames)
        left.initialize(repeating: 0, count: capacityFrames)
        right = .allocate(capacity: capacityFrames)
        right.initialize(repeating: 0, count: capacityFrames)
        tags = .allocate(capacity: tagCapacity)
        tags.initialize(repeating: Tag(outputStart: 0, frameCount: 0, sourceStart: 0, sourceEnd: 0), count: tagCapacity)
    }

    deinit {
        left.deallocate()
        right.deallocate()
        tags.deallocate()
    }

    // MARK: Producer

    var writableFrames: Int {
        capacity - (writeIndex.load(ordering: .relaxed) - readIndex.load(ordering: .acquiring))
    }

    var writableTags: Int {
        tagCapacity - (tagWriteIndex.load(ordering: .relaxed) - tagReadIndex.load(ordering: .acquiring))
    }

    /// Monotonic count of frames ever written (never wraps on 64-bit).
    var writtenFrames: Int { writeIndex.load(ordering: .relaxed) }

    /// Writes the whole block or nothing; returns `false` when there is not enough room.
    @discardableResult
    func write(
        left sourceLeft: UnsafePointer<Float>,
        right sourceRight: UnsafePointer<Float>,
        frameCount: Int,
        sourceStart: Int64,
        sourceEnd: Int64
    ) -> Bool {
        guard frameCount > 0 else { return true }
        guard frameCount <= writableFrames, writableTags > 0 else { return false }
        let w = writeIndex.load(ordering: .relaxed)
        copyIn(sourceLeft, to: left, at: w, count: frameCount)
        copyIn(sourceRight, to: right, at: w, count: frameCount)
        let t = tagWriteIndex.load(ordering: .relaxed)
        tags[t & tagMask] = Tag(outputStart: w, frameCount: frameCount, sourceStart: sourceStart, sourceEnd: sourceEnd)
        tagWriteIndex.store(t + 1, ordering: .releasing)
        writeIndex.store(w + frameCount, ordering: .releasing)
        return true
    }

    func markEndOfStream() {
        eofOutputIndex.store(writeIndex.load(ordering: .relaxed), ordering: .releasing)
    }

    func clearEndOfStream() {
        eofOutputIndex.store(-1, ordering: .releasing)
    }

    /// Discards everything written so far once the consumer next reads, and reports `positionFrame` until new
    /// blocks arrive. `token` must increase with every request; it is echoed back via `handledFlushToken`.
    func requestFlush(token: Int, positionFrame: Int64) {
        eofOutputIndex.store(-1, ordering: .releasing)
        let sequence = flushSequence.load(ordering: .relaxed)
        flushSequence.store(sequence + 1, ordering: .relaxed)
        atomicMemoryFence(ordering: .releasing)
        flushToken.store(token, ordering: .relaxed)
        flushReadTarget.store(writeIndex.load(ordering: .relaxed), ordering: .relaxed)
        flushTagTarget.store(tagWriteIndex.load(ordering: .relaxed), ordering: .relaxed)
        flushPosition.store(positionFrame, ordering: .relaxed)
        flushSequence.store(sequence + 2, ordering: .releasing)
    }

    // MARK: Consumer (real-time)

    /// Applies any pending producer flush immediately and reports whether a flush took effect,
    /// letting downstream render-thread DSP (such as `WSOLATimeStretcher`) clear its state in lockstep.
    @discardableResult
    func consumePendingFlush() -> Bool {
        applyPendingFlush()
    }

    /// Copies up to `frameCount` frames and returns how many were available. Never blocks.
    /// Pass `applyFlush: false` when the caller applies flushes explicitly via `consumePendingFlush()` so a
    /// mid-render flush stops pulling pre-flush frames until the caller resets downstream DSP in lockstep.
    func read(
        left destinationLeft: UnsafeMutablePointer<Float>,
        right destinationRight: UnsafeMutablePointer<Float>,
        frameCount: Int,
        applyFlush: Bool = true
    ) -> Int {
        if applyFlush {
            _ = applyPendingFlush()
        } else if flushSequence.load(ordering: .acquiring) != appliedFlushSequence.load(ordering: .relaxed) {
            return 0
        }
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        let n = max(0, min(frameCount, w - r))
        if n > 0 {
            copyOut(from: left, at: r, to: destinationLeft, count: n)
            copyOut(from: right, at: r, to: destinationRight, count: n)
            readIndex.store(r + n, ordering: .releasing)
        }
        updatePosition(readIndex: r + n)
        if n < frameCount {
            underruns.add(frameCount - n, ordering: .relaxed)
        }
        return n
    }

    // MARK: Observers

    /// Source frame of the next frame the consumer will play.
    var currentSourceFrame: Int64 { position.load(ordering: .relaxed) }
    var consumedFrames: Int { readIndex.load(ordering: .acquiring) }
    var handledFlushToken: Int { appliedFlushToken.load(ordering: .acquiring) }
    var underrunFrameCount: Int { underruns.load(ordering: .relaxed) }
    /// True once the producer has marked EOF and the consumer has pulled up to that output index.
    var isAtEndOfStream: Bool {
        let eof = eofOutputIndex.load(ordering: .acquiring)
        return eof >= 0 && readIndex.load(ordering: .relaxed) >= eof
    }

    /// Monotonic count of source frames removed by Smart Speed in blocks the consumer has fully played
    /// (flushed, unplayed blocks never count).
    var playedCompressedFrames: Int64 { compressedFrames.load(ordering: .relaxed) }

    // MARK: Private

    private func applyPendingFlush() -> Bool {
        let sequence = flushSequence.load(ordering: .acquiring)
        guard sequence & 1 == 0, sequence != appliedFlushSequence.load(ordering: .relaxed) else { return false }
        let token = flushToken.load(ordering: .relaxed)
        let readTarget = flushReadTarget.load(ordering: .relaxed)
        let tagTarget = flushTagTarget.load(ordering: .relaxed)
        let positionTarget = flushPosition.load(ordering: .relaxed)
        atomicMemoryFence(ordering: .acquiring)
        guard flushSequence.load(ordering: .relaxed) == sequence else { return false }
        readIndex.store(readTarget, ordering: .releasing)
        tagReadIndex.store(tagTarget, ordering: .releasing)
        position.store(positionTarget, ordering: .relaxed)
        appliedFlushSequence.store(sequence, ordering: .relaxed)
        appliedFlushToken.store(token, ordering: .releasing)
        return true
    }

    private func updatePosition(readIndex r: Int) {
        var tr = tagReadIndex.load(ordering: .relaxed)
        let tw = tagWriteIndex.load(ordering: .acquiring)
        guard tr < tw else { return }
        while tr + 1 < tw {
            let tag = tags[tr & tagMask]
            if tag.outputStart + tag.frameCount > r { break }
            let removed = tag.sourceEnd - tag.sourceStart - Int64(tag.frameCount)
            if removed > 0 { compressedFrames.add(removed, ordering: .relaxed) }
            tr += 1
        }
        let tag = tags[tr & tagMask]
        let offset = Int64(min(max(r - tag.outputStart, 0), tag.frameCount))
        let span = tag.sourceEnd - tag.sourceStart
        position.store(tag.sourceStart + span * offset / Int64(max(tag.frameCount, 1)), ordering: .relaxed)
        tagReadIndex.store(tr, ordering: .releasing)
    }

    @inline(__always)
    private func copyIn(_ source: UnsafePointer<Float>, to storage: UnsafeMutablePointer<Float>, at index: Int, count: Int) {
        let start = index & frameMask
        let first = min(count, capacity - start)
        (storage + start).update(from: source, count: first)
        if first < count {
            storage.update(from: source + first, count: count - first)
        }
    }

    @inline(__always)
    private func copyOut(from storage: UnsafeMutablePointer<Float>, at index: Int, to destination: UnsafeMutablePointer<Float>, count: Int) {
        let start = index & frameMask
        let first = min(count, capacity - start)
        destination.update(from: storage + start, count: first)
        if first < count {
            (destination + first).update(from: storage, count: count - first)
        }
    }
}
