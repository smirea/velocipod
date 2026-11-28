import AVFoundation

struct LoudnessScanResult: Hashable, Sendable {
    /// ITU-R BS.1770-4 gated integrated loudness of the decoded 44.1 kHz stereo stream; `nil` for silence.
    let integratedLufs: Double?
    /// Duration counted from decoded frames, which is exact even for VBR MP3s with wrong headers.
    let durationSeconds: Double
    let chapters: [MediaChapter]
}

/// Post-download analysis that feeds Voice Boost's static gain, the true duration, and local chapters.
/// Decodes through the same `LocalFileByteSource` path as playback, so it measures exactly what will be played.
enum LoudnessScanner {
    @concurrent
    static func scan(fileURL: URL) async throws -> LoudnessScanResult {
        let source = try LocalFileByteSource(url: fileURL)
        var meter = IntegratedLoudnessMeter(sampleRate: source.sampleRate)
        let chunk = 32_768
        let left = UnsafeMutablePointer<Float>.allocate(capacity: chunk)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: chunk)
        defer {
            left.deallocate()
            right.deallocate()
        }
        var decodedFrames: Int64 = 0
        while true {
            try Task.checkCancellation()
            let n = try source.read(left: left, right: right, maxFrames: chunk)
            if n == 0 { break }
            meter.process(left: left, right: right, frameCount: n)
            decodedFrames += Int64(n)
        }
        let durationSeconds = TimelineMapper.standard.seconds(forFrames: decodedFrames)
        return LoudnessScanResult(
            integratedLufs: meter.integratedLUFS,
            durationSeconds: durationSeconds,
            chapters: await chapters(fileURL: fileURL, durationSeconds: durationSeconds)
        )
    }

    /// AVFoundation chapters first (QuickTime chapter tracks, ID3 `CHAP` in most MP3s); Nero `chpl` atoms and
    /// raw ID3 frames, which AVFoundation skips, come from `ChapterParser`.
    @concurrent
    static func chapters(fileURL: URL, durationSeconds: Double) async -> [MediaChapter] {
        let fromAsset = await assetChapters(fileURL: fileURL, durationSeconds: durationSeconds)
        if !fromAsset.isEmpty { return fromAsset }
        guard let data = try? Data(contentsOf: fileURL, options: .alwaysMapped) else { return [] }
        // Sniff magic bytes because downloaded episodes use `.audio` rather than `.mp3`/`.m4a`.
        if isMP3(data: data, fileURL: fileURL) {
            return ChapterParser.parseID3Chapters(from: data)
        }
        return ChapterParser.parseNeroChpl(from: data, totalDurationSeconds: durationSeconds)
    }

    private static func isMP3(data: Data, fileURL: URL) -> Bool {
        if fileURL.pathExtension.lowercased() == "mp3" { return true }
        guard data.count >= 3 else { return false }
        let b0 = data[data.startIndex]
        let b1 = data[data.startIndex + 1]
        let b2 = data[data.startIndex + 2]
        if b0 == 0x49 && b1 == 0x44 && b2 == 0x33 { return true } // "ID3"
        if b0 == 0xFF && (b1 & 0xE0) == 0xE0 { return true } // MPEG sync
        return false
    }

    private static func assetChapters(fileURL: URL, durationSeconds: Double) async -> [MediaChapter] {
        let asset = AVURLAsset(url: fileURL)
        guard let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages),
              !groups.isEmpty else { return [] }
        var chapters: [MediaChapter] = []
        for (index, group) in groups.enumerated() {
            let start = group.timeRange.start.seconds
            let end = group.timeRange.end.seconds
            guard start.isFinite else { continue }
            let titleItem = AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle).first
            let title = (try? await titleItem?.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            chapters.append(MediaChapter(
                id: index,
                title: title.isEmpty ? "Chapter \(index + 1)" : title,
                startSeconds: start,
                endSeconds: end.isFinite ? max(start, end) : max(start, durationSeconds)
            ))
        }
        return chapters
    }
}
