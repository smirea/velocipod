import Foundation

struct MediaChapter: Codable, Hashable, Identifiable, Sendable {
    let id: Int
    let title: String
    let startSeconds: Double
    let endSeconds: Double
}

/// Pure-Swift fallback parser for Nero MP4 `chpl` chapters (which AVAsset ignores) and ID3v2 `CHAP` frames.
enum ChapterParser {
    /// Parses a Nero `chpl` atom from an MP4/M4B file or buffer (`moov -> udta -> chpl`).
    static func parseNeroChpl(from data: Data, totalDurationSeconds: Double) -> [MediaChapter] {
        guard let chplPayload = findAtomPayload(named: "chpl", in: data, range: 0..<data.count) else {
            return []
        }
        // chpl box: version (1), flags (3), reserved/unknown (1 if v1 else 0), count (4 if v1 else 1)
        guard chplPayload.count >= 9 else { return [] }
        let base = chplPayload.startIndex
        let version = chplPayload[base]
        var cursor: Int
        let count: Int
        if version == 1 {
            guard chplPayload.count >= 9 else { return [] }
            count = Int(readUInt32BE(chplPayload, at: base + 5))
            cursor = base + 9
        } else {
            count = Int(chplPayload[base + 4])
            cursor = base + 5
        }
        guard count > 0, count < 10_000 else { return [] }
        var raw: [(start: Double, title: String)] = []
        raw.reserveCapacity(count)
        for _ in 0..<count {
            guard cursor + 9 <= chplPayload.endIndex else { break }
            let ticks = readUInt64BE(chplPayload, at: cursor)
            cursor += 8
            let titleLen = Int(chplPayload[cursor])
            cursor += 1
            guard cursor + titleLen <= chplPayload.endIndex else { break }
            let titleData = chplPayload[cursor..<(cursor + titleLen)]
            let title = String(decoding: titleData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            cursor += titleLen
            raw.append((Double(ticks) / 10_000_000.0, title))
        }
        return raw.enumerated().map { idx, item in
            let nextStart = idx + 1 < raw.count ? raw[idx + 1].start : max(totalDurationSeconds, item.start)
            return MediaChapter(
                id: idx,
                title: item.title.isEmpty ? "Chapter \(idx + 1)" : item.title,
                startSeconds: item.start,
                endSeconds: max(item.start, nextStart)
            )
        }
    }

    /// Parses a Podcasting 2.0 `<podcast:chapters>` JSON file. Entries marked `"toc": false` are hidden
    /// markers (artwork or link changes), not chapters a listener navigates.
    static func parsePodcastChaptersJSON(_ data: Data, totalDurationSeconds: Double) -> [MediaChapter] {
        struct File: Decodable {
            struct Entry: Decodable {
                let startTime: Double
                let endTime: Double?
                let title: String?
                let toc: Bool?
            }
            let chapters: [Entry]
        }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
        let entries = file.chapters.filter { $0.toc != false }.sorted { $0.startTime < $1.startTime }
        return entries.enumerated().map { idx, entry in
            let nextStart = idx + 1 < entries.count ? entries[idx + 1].startTime : max(totalDurationSeconds, entry.startTime)
            let title = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return MediaChapter(
                id: idx,
                title: title.isEmpty ? "Chapter \(idx + 1)" : title,
                startSeconds: entry.startTime,
                endSeconds: max(entry.startTime, entry.endTime ?? nextStart)
            )
        }
    }

    /// Reads chapters from show notes that list one timestamp per line, like `(00:04:31) – Title` or
    /// `0:04:31 - Title`. Needs at least two lines in ascending order, so a stray time in prose isn't a chapter.
    static func parseShowNotesTimestamps(_ notes: String, totalDurationSeconds: Double) -> [MediaChapter] {
        guard let line = try? NSRegularExpression(
            pattern: #"^[\s•*\-]*[(\[]?(?:(\d{1,2}):)?(\d{1,2}):(\d{2})[)\]]?\s*[-–—:|]?\s*(.+)$"#,
            options: .anchorsMatchLines
        ) else { return [] }
        let ns = notes as NSString
        var raw: [(start: Double, title: String)] = []
        for match in line.matches(in: notes, range: NSRange(location: 0, length: ns.length)) {
            func part(_ i: Int) -> String? {
                let range = match.range(at: i)
                return range.location == NSNotFound ? nil : ns.substring(with: range)
            }
            let hours = part(1).flatMap(Double.init) ?? 0
            guard let minutes = part(2).flatMap(Double.init), let seconds = part(3).flatMap(Double.init),
                  let title = part(4)?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { continue }
            let start = hours * 3600 + minutes * 60 + seconds
            guard start > (raw.last?.start ?? -1) else { return [] }
            raw.append((start, title))
        }
        guard raw.count >= 2 else { return [] }
        return raw.enumerated().map { idx, item in
            let nextStart = idx + 1 < raw.count ? raw[idx + 1].start : max(totalDurationSeconds, item.start)
            return MediaChapter(id: idx, title: item.title, startSeconds: item.start, endSeconds: nextStart)
        }
    }

    /// Parses ID3v2.3 / ID3v2.4 `CHAP` frames from an MP3 header buffer.
    static func parseID3Chapters(from data: Data) -> [MediaChapter] {
        guard data.count >= 10,
              data[0] == 0x49, data[1] == 0x44, data[2] == 0x33 else { return [] } // "ID3"
        let version = data[3]
        guard version == 3 || version == 4 else { return [] }
        let tagSize = readSyncSafeUInt32(data, at: 6)
        let end = min(data.count, 10 + Int(tagSize))
        var cursor = 10
        var chapters: [(start: Double, end: Double, title: String)] = []
        while cursor + 10 <= end {
            if data[cursor] == 0 { break }
            let frameID = String(decoding: data[cursor..<(cursor + 4)], as: UTF8.self)
            let frameSize = version == 4
                ? Int(readSyncSafeUInt32(data, at: cursor + 4))
                : Int(readUInt32BE(data, at: cursor + 4))
            cursor += 10
            guard frameSize > 0, cursor + frameSize <= end else { break }
            let payload = data[cursor..<(cursor + frameSize)]
            cursor += frameSize
            if frameID == "CHAP", let parsed = parseID3ChapPayload(payload, version: version) {
                chapters.append(parsed)
            }
        }
        chapters.sort { $0.start < $1.start }
        return chapters.enumerated().map { idx, item in
            MediaChapter(
                id: idx,
                title: item.title.isEmpty ? "Chapter \(idx + 1)" : item.title,
                startSeconds: item.start,
                endSeconds: max(item.start, item.end)
            )
        }
    }

    private static func parseID3ChapPayload(_ payload: Data, version: UInt8) -> (Double, Double, String)? {
        guard let nulIndex = payload.firstIndex(of: 0) else { return nil }
        let timeOffset = nulIndex + 1
        guard timeOffset + 16 <= payload.endIndex else { return nil }
        let startMs = readUInt32BE(payload, at: timeOffset)
        let endMs = readUInt32BE(payload, at: timeOffset + 4)
        var sub = timeOffset + 16
        var title = ""
        while sub + 10 <= payload.endIndex {
            let subID = String(decoding: payload[sub..<(sub + 4)], as: UTF8.self)
            let subSize = version == 4
                ? Int(readSyncSafeUInt32(payload, at: sub + 4))
                : Int(readUInt32BE(payload, at: sub + 4))
            sub += 10
            guard subSize > 0, sub + subSize <= payload.endIndex else { break }
            if subID == "TIT2", subSize > 1 {
                title = decodeID3Text(payload[sub..<(sub + subSize)])
            }
            sub += subSize
        }
        return (Double(startMs) / 1000.0, Double(endMs) / 1000.0, title)
    }

    private static func decodeID3Text(_ bytes: Data) -> String {
        guard let encoding = bytes.first else { return "" }
        let content = bytes.dropFirst()
        let decoded: String
        switch encoding {
        case 0: decoded = String(data: content, encoding: .isoLatin1) ?? ""
        case 1: decoded = String(data: content, encoding: .utf16) ?? ""
        case 2: decoded = String(data: content, encoding: .utf16BigEndian) ?? ""
        case 3: decoded = String(decoding: content, as: UTF8.self)
        default: decoded = String(decoding: content, as: UTF8.self)
        }
        return decoded.trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespacesAndNewlines))
    }

    private static let containerAtoms: Set<String> = ["moov", "udta"]

    private static func findAtomPayload(named target: String, in data: Data, range: Range<Int>) -> Data? {
        var pos = range.lowerBound
        while pos + 8 <= range.upperBound {
            let size32 = Int(readUInt32BE(data, at: pos))
            let type = String(decoding: data[(pos + 4)..<(pos + 8)], as: UTF8.self)
            var headerSize = 8
            let atomSize: Int
            if size32 == 1 {
                guard pos + 16 <= range.upperBound else { return nil }
                atomSize = Int(readUInt64BE(data, at: pos + 8))
                headerSize = 16
            } else if size32 == 0 {
                atomSize = range.upperBound - pos
            } else {
                atomSize = size32
            }
            guard atomSize >= headerSize, pos + atomSize <= range.upperBound else { return nil }
            let payloadRange = (pos + headerSize)..<(pos + atomSize)
            if type == target {
                return data[payloadRange]
            }
            if containerAtoms.contains(type), let nested = findAtomPayload(named: target, in: data, range: payloadRange) {
                return nested
            }
            pos += atomSize
        }
        return nil
    }

    private static func readUInt32BE(_ data: Data, at index: Int) -> UInt32 {
        (UInt32(data[index]) << 24)
            | (UInt32(data[index + 1]) << 16)
            | (UInt32(data[index + 2]) << 8)
            | UInt32(data[index + 3])
    }

    private static func readUInt64BE(_ data: Data, at index: Int) -> UInt64 {
        (UInt64(readUInt32BE(data, at: index)) << 32) | UInt64(readUInt32BE(data, at: index + 4))
    }

    private static func readSyncSafeUInt32(_ data: Data, at index: Int) -> UInt32 {
        (UInt32(data[index] & 0x7F) << 21)
            | (UInt32(data[index + 1] & 0x7F) << 14)
            | (UInt32(data[index + 2] & 0x7F) << 7)
            | UInt32(data[index + 3] & 0x7F)
    }
}
