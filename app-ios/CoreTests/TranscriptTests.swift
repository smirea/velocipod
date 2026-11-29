import Foundation
import Testing
@testable import Core

@Suite("Transcript")
struct TranscriptTests {
    private let file = """
        {"version":1,"engine":"fluidaudio-v0.18.5/parakeet-ultra","segments":[
          [7.28,22.8,"Audible Studios presents Artemis.",1],
          [23.04,30.6,"Chapter 1 I bounded over the grey dusty terrain.",0],
          [30.8,35.7,"Its airlock stood distressingly far away.",0],
          [71.2,72.1,"Metal fatigue.",1]
        ]}
        """

    @Test("The transcripts.ts wire format decodes into sentences with their times, text and paragraph starts")
    func decodesWireFormat() throws {
        let transcript = try Transcript.decode(Data(file.utf8))
        #expect(transcript.engine == "fluidaudio-v0.18.5/parakeet-ultra")
        #expect(transcript.sentences.count == 4)
        #expect(transcript.sentences[1] == .init(start: 23.04, end: 30.6, text: "Chapter 1 I bounded over the grey dusty terrain.", startsParagraph: false))
        #expect(transcript.sentences.map(\.startsParagraph) == [true, false, false, true])
        #expect(throws: Transcript.DecodeError.unsupportedVersion(2)) {
            try Transcript.decode(Data(#"{"version":2,"engine":"x","segments":[]}"#.utf8))
        }
    }

    @Test("The playing sentence is the last one starting at or before the position, and a chapter start opens a titled paragraph")
    func playingSentenceAndChapterParagraphs() throws {
        let transcript = try Transcript.decode(Data(file.utf8))
        #expect(transcript.sentenceIndex(at: 0) == nil)
        #expect(transcript.sentenceIndex(at: 23.04) == 1)
        #expect(transcript.sentenceIndex(at: 50) == 2)
        #expect(transcript.sentenceIndex(at: 10_000) == 3)

        let chapters = [
            MediaChapter(id: 0, title: "Opening Credits", startSeconds: 0, endSeconds: 23),
            MediaChapter(id: 1, title: "Chapter 1", startSeconds: 23, endSeconds: 600),
        ]
        let paragraphs = transcript.paragraphs(chapters: chapters)
        #expect(paragraphs.map(\.sentences) == [0..<1, 1..<3, 3..<4])
        #expect(paragraphs.map(\.chapterTitle) == ["Opening Credits", "Chapter 1", nil])
    }
}
