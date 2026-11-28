import Foundation
import Testing
@testable import Core

@Suite("Chapter & OPML Parsing")
struct ParsingTests {
    @Test("Overcast extended OPML preserves played state, progress seconds, and playlists")
    func overcastExtendedOPML() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="1.0">
          <body>
            <outline text="playlists">
              <outline type="podcast-playlist" title="Daily" smart="1" sorting="newest-to-oldest" includePodcastIds="101,102" priorityPodcastIds="101"/>
            </outline>
            <outline text="feeds">
              <outline type="rss" text="ATP" title="Accidental Tech Podcast" xmlUrl="https://atp.fm/rss" overcastId="101">
                <outline type="podcast-episode" title="Episode 600" enclosureUrl="https://cdn.atp.fm/600.mp3" played="0" progress="1425" pubDate="2026-11-01T12:00:00Z"/>
                <outline type="podcast-episode" title="Episode 599" enclosureUrl="https://cdn.atp.fm/599.mp3" played="1" progress="5400" pubDate="2026-10-25T12:00:00Z"/>
              </outline>
            </outline>
          </body>
        </opml>
        """
        let result = try OPMLParser.parse(Data(xml.utf8))
        #expect(result.playlists.count == 1)
        #expect(result.playlists[0].title == "Daily")
        #expect(result.playlists[0].smart == true)
        #expect(result.playlists[0].priorityPodcastIds == ["101"])
        #expect(result.podcasts.count == 1)
        #expect(result.podcasts[0].feedURL == "https://atp.fm/rss")
        #expect(result.podcasts[0].episodes.count == 2)
        #expect(result.podcasts[0].episodes[0].progressSeconds == 1425)
        #expect(result.podcasts[0].episodes[0].played == false)
        #expect(result.podcasts[0].episodes[1].played == true)
    }

    @Test("Podcasting 2.0 chapters JSON lists table-of-contents entries in time order, each ending where the next starts")
    func podcastChaptersJSON() {
        let json = """
        {"version":"1.2.0","chapters":[
          {"startTime":300.5,"title":"Interview"},
          {"startTime":0,"title":"Intro"},
          {"startTime":120,"title":"Sponsor art","toc":false},
          {"startTime":1800,"title":"  "}
        ]}
        """
        let chapters = ChapterParser.parsePodcastChaptersJSON(Data(json.utf8), totalDurationSeconds: 3600)
        #expect(chapters.map(\.title) == ["Intro", "Interview", "Chapter 3"])
        #expect(chapters.map(\.startSeconds) == [0, 300.5, 1800])
        #expect(chapters.map(\.endSeconds) == [300.5, 1800, 3600])
    }

    @Test("Show notes with one timestamp per line become chapters; a lone time in prose does not")
    func showNotesTimestamps() {
        let notes = """
        I responded to the strongest objections, which took 1:30 to explain.

        Timestamps
        (00:00:00) – Do you have a real job?
        (00:12:05) – Compute bottlenecks
        1:02:10 - Predictions for 2027
        """
        let chapters = ChapterParser.parseShowNotesTimestamps(notes, totalDurationSeconds: 4000)
        #expect(chapters.map(\.title) == ["Do you have a real job?", "Compute bottlenecks", "Predictions for 2027"])
        #expect(chapters.map(\.startSeconds) == [0, 725, 3730])
        #expect(chapters.last?.endSeconds == 4000)
        #expect(ChapterParser.parseShowNotesTimestamps("We talked for 1:30:00 about it.", totalDurationSeconds: 4000).isEmpty)
    }

    @Test("SkipSegmentResolver skips intro, ad, and outro without re-triggering bypassed segments")
    func skipSegmentsBypass() {
        let ad = SkipSegment(startSeconds: 120, endSeconds: 180, kind: .ad)
        let segments = SkipSegmentResolver.effectiveSegments(
            explicit: [ad],
            introSkipSeconds: 30,
            outroSkipSeconds: 20,
            durationSeconds: 600
        )
        #expect(segments.count == 3)
        #expect(SkipSegmentResolver.targetToSkip(at: 10, segments: segments)?.kind == .intro)
        #expect(SkipSegmentResolver.targetToSkip(at: 135, segments: segments)?.kind == .ad)
        #expect(SkipSegmentResolver.targetToSkip(at: 135, segments: segments, bypassedStarts: [120]) == nil)
        #expect(SkipSegmentResolver.targetToSkip(at: 585, segments: segments)?.kind == .outro)
    }
}
