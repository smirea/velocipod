import Foundation

/// A book's transcript as `scripts/transcripts.ts` writes it: `{ "version": 1, "engine": "…", "segments": [[start, end, "text", startsParagraph]] }`,
/// one segment per sentence, sorted by start.
struct Transcript: Sendable, Equatable {
    struct Sentence: Sendable, Equatable {
        let start: Double
        let end: Double
        let text: String
        let startsParagraph: Bool
    }

    struct Paragraph: Sendable, Equatable, Identifiable {
        /// Index of the paragraph's first sentence.
        var id: Int { sentences.lowerBound }
        let sentences: Range<Int>
        /// Set on the paragraph a chapter opens with.
        let chapterTitle: String?
    }

    enum DecodeError: Error, Equatable {
        case unsupportedVersion(Int)
    }

    let engine: String
    let sentences: [Sentence]

    static func decode(_ data: Data) throws -> Transcript {
        let file = try JSONDecoder().decode(File.self, from: data)
        guard file.version == 1 else { throw DecodeError.unsupportedVersion(file.version) }
        return Transcript(engine: file.engine, sentences: file.segments.map(\.sentence))
    }

    /// The sentence playing at `seconds`: the last one that starts at or before it.
    func sentenceIndex(at seconds: Double) -> Int? {
        var low = 0
        var high = sentences.count
        while low < high {
            let mid = (low + high) / 2
            if sentences[mid].start <= seconds { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : low - 1
    }

    /// Paragraphs as the transcript marks them, with an extra break where each chapter starts so it opens under its title.
    func paragraphs(chapters: [MediaChapter]) -> [Paragraph] {
        var chapterAt: [Int: String] = [:]
        for chapter in chapters {
            let index = sentenceIndex(at: chapter.startSeconds + 0.5) ?? 0
            if chapterAt[index] == nil { chapterAt[index] = chapter.title }
        }
        var paragraphs: [Paragraph] = []
        var start = 0
        for index in sentences.indices.dropFirst() where sentences[index].startsParagraph || chapterAt[index] != nil {
            paragraphs.append(Paragraph(sentences: start..<index, chapterTitle: chapterAt[start]))
            start = index
        }
        if !sentences.isEmpty {
            paragraphs.append(Paragraph(sentences: start..<sentences.count, chapterTitle: chapterAt[start]))
        }
        return paragraphs
    }

    private struct File: Decodable {
        let version: Int
        let engine: String
        let segments: [Segment]
    }

    private struct Segment: Decodable {
        let sentence: Sentence

        init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            sentence = Sentence(
                start: try row.decode(Double.self),
                end: try row.decode(Double.self),
                text: try row.decode(String.self),
                startsParagraph: try row.decode(Int.self) == 1
            )
        }
    }
}
