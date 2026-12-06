import Foundation
import Testing
@testable import Core

@Suite("Show notes parsing")
struct ShowNotesParserTests {
    private func links(in attributed: AttributedString) -> [(text: String, url: String)] {
        attributed.runs.compactMap { run in
            guard let url = run.link else { return nil }
            let slice = String(attributed[run.range].characters)
            return (slice, url.absoluteString)
        }
    }

    @Test("HTML anchor tags keep their entity-decoded targets while unsafe schemes stay plain text, and bare URLs and emails auto-link without swallowing punctuation")
    func anchorAndAutoLinkification() {
        let html = """
        <p>Read <a href="https://example.com/post?a=1&amp;b=2"><strong>Example &amp; Co</strong></a>,
        not <a href="javascript:alert(1)">bad script</a> or <a href="#top">fragment</a>.</p>
        <p>See (https://en.wikipedia.org/wiki/War_(film)), www.relay.fm/show, megaphone.fm/adchoices., and email marketing@triggerpod.co.uk.</p>
        <p>Hosts (@konstantinkisin) and (@francisjfoster) discuss U.S. policy and v1.2.</p>
        """
        let parsed = ShowNotesParser.parse(html, trimSponsors: false)
        let found = links(in: parsed.description)

        #expect(found.contains { $0.text == "Example & Co" && $0.url == "https://example.com/post?a=1&b=2" })
        #expect(found.contains { $0.text == "https://en.wikipedia.org/wiki/War_(film)" && $0.url == "https://en.wikipedia.org/wiki/War_(film)" })
        #expect(found.contains { $0.text == "www.relay.fm/show" && $0.url == "https://www.relay.fm/show" })
        #expect(found.contains { $0.text == "megaphone.fm/adchoices" && $0.url == "https://megaphone.fm/adchoices" })
        #expect(found.contains { $0.text == "marketing@triggerpod.co.uk" && $0.url == "mailto:marketing@triggerpod.co.uk" })
        #expect(!found.contains { $0.text.contains("bad script") || $0.text.contains("fragment") })
        #expect(!found.contains { $0.text.contains("konstantinkisin") || $0.text.contains("U.S.") || $0.text.contains("v1.2") })
        #expect(parsed.descriptionText.contains("bad script"))
    }

    @Test("TRIGGERnometry show notes move top sponsors and bottom promo, support, merch, advertise, and ad-choice blocks into sponsors while starting the description with the episode summary")
    func triggernometryTrimAndLinks() throws {
        let raw = """
        Triggernometry is proudly independent. Thanks to the sponsors below for making that possible:

        - GET YOUR TRIGGER FUEL - https://fuel.triggerpod.co.uk

        Historian Paul Rahe joins Triggernometry to explain why societies go to war, from ancient Rome and Athens to today, and why the Spartans were less warlike than the Athenians. He covers how commerce and science changed the way nations get rich, why nuclear weapons will keep spreading, and what the Iran war and the war in Ukraine tell us about the limits of intervention.

        Join our exclusive TRIGGERnometry community on Substack! https://triggernometry.substack.com/

        OR Support TRIGGERnometry Here:
        Bitcoin: bc1qm6vvhduc6s3rvy8u76sllmrfpynfv94qw8p8d5

        Shop Merch here - https://shop.triggerpod.co.uk/

        Advertise on Triggernometry: https://trigger-brands.com | or enquire at marketing@triggerpod.co.uk

        Find TRIGGERnometry on Social Media:

        https://twitter.com/triggerpod
        https://www.facebook.com/triggerpod/
        https://www.instagram.com/triggerpod/

        About TRIGGERnometry:

        Stand-up comedians Konstantin Kisin (@konstantinkisin) and Francis Foster (@francisjfoster) make sense of politics, economics, free speech, AI, drug policy and WW3 with the help of presidential advisors, renowned economists, award-winning journalists, controversial writers, leading scientists and notorious comedians.

        Learn more about your ad choices. Visit megaphone.fm/adchoices
        """

        let parsed = ShowNotesParser.parse(raw)
        #expect(parsed.descriptionText.hasPrefix("Historian Paul Rahe joins Triggernometry"))
        #expect(!parsed.descriptionText.contains("TRIGGER FUEL"))
        #expect(!parsed.descriptionText.contains("Substack"))
        #expect(!parsed.descriptionText.contains("Bitcoin"))
        #expect(!parsed.descriptionText.contains("Shop Merch"))
        #expect(!parsed.descriptionText.contains("Advertise on Triggernometry"))
        #expect(!parsed.descriptionText.contains("megaphone.fm/adchoices"))
        #expect(parsed.descriptionText.contains("https://twitter.com/triggerpod"))

        let sponsors = try #require(parsed.sponsors)
        let sponsorsText = try #require(parsed.sponsorsText)
        #expect(sponsorsText.contains("TRIGGER FUEL"))
        #expect(sponsorsText.contains("Substack"))
        #expect(sponsorsText.contains("Bitcoin: bc1qm6vvhduc6s3rvy8u76sllmrfpynfv94qw8p8d5"))
        #expect(sponsorsText.contains("Shop Merch"))
        #expect(sponsorsText.contains("Advertise on Triggernometry"))
        #expect(sponsorsText.contains("megaphone.fm/adchoices"))

        let sponsorLinks = links(in: sponsors)
        #expect(sponsorLinks.contains { $0.url == "https://fuel.triggerpod.co.uk" })
        #expect(sponsorLinks.contains { $0.url == "https://triggernometry.substack.com/" })
        #expect(sponsorLinks.contains { $0.url == "https://shop.triggerpod.co.uk/" })
        #expect(sponsorLinks.contains { $0.url == "https://trigger-brands.com" })
        #expect(sponsorLinks.contains { $0.url == "mailto:marketing@triggerpod.co.uk" })
        #expect(sponsorLinks.contains { $0.url == "https://megaphone.fm/adchoices" })

        let descriptionLinks = links(in: parsed.description)
        #expect(descriptionLinks.contains { $0.url == "https://twitter.com/triggerpod" })
        #expect(descriptionLinks.contains { $0.url == "https://www.facebook.com/triggerpod/" })
        #expect(descriptionLinks.contains { $0.url == "https://www.instagram.com/triggerpod/" })
    }

    @Test("HTML sponsor lists stop before topic links, timestamps, or episode prose and preserve non-sponsor anchors")
    func htmlSponsorListStopsBeforeContent() throws {
        let html = """
        <p>We review Swift 6 concurrency and state-sponsored cyberattacks in the advertising industry.</p>
        <p>Support for Ukraine on the European front is shifting after this week's summit.</p>
        <p>Sponsored by:</p>
        <ul>
          <li><a href="https://squarespace.com/atp">Squarespace</a>: Make your next move. Use code ATP for 10% off.</li>
          <li><a href="https://tailscale.com/atp">Tailscale</a>: A secure network that just works.</li>
        </ul>
        <p>Links:</p>
        <ul>
          <li><a href="https://swift.org">Swift.org</a></li>
          <li><a href="https://apple.com/mac">Mac lineup</a></li>
        </ul>
        <p>Timestamps:</p>
        <p>(00:00:00) – Intro<br>(00:15:00) – Concurrency</p>
        <p>Become a member for ad-free episodes: <a href="https://atp.fm/join">atp.fm/join</a></p>
        """

        let parsed = ShowNotesParser.parse(html)
        #expect(parsed.descriptionText.contains("state-sponsored cyberattacks in the advertising industry"))
        #expect(parsed.descriptionText.contains("Support for Ukraine on the European front"))
        #expect(parsed.descriptionText.contains("Swift.org"))
        #expect(parsed.descriptionText.contains("Mac lineup"))
        #expect(parsed.descriptionText.contains("(00:15:00) – Concurrency"))
        #expect(!parsed.descriptionText.contains("Squarespace"))
        #expect(!parsed.descriptionText.contains("Tailscale"))
        #expect(!parsed.descriptionText.contains("atp.fm/join"))

        let sponsorsText = try #require(parsed.sponsorsText)
        #expect(sponsorsText.contains("Squarespace"))
        #expect(sponsorsText.contains("Tailscale"))
        #expect(sponsorsText.contains("atp.fm/join"))

        let descLinks = links(in: parsed.description)
        #expect(descLinks.contains { $0.text == "Swift.org" && $0.url == "https://swift.org" })
        #expect(descLinks.contains { $0.text == "Mac lineup" && $0.url == "https://apple.com/mac" })

        let chapters = ChapterParser.parseShowNotesTimestamps(Formatters.showNotes(html), totalDurationSeconds: 3600)
        #expect(chapters.map(\.title) == ["Intro", "Concurrency"])
    }

    @Test("Single-newline sponsor headers and items inside one paragraph still move to sponsors while following prose stays in the description")
    func singleNewlineSponsorParagraph() throws {
        let html = """
        <p>An overview of Roman fiscal policy.</p>
        <p>Sponsors:<br><a href="https://acme.com">Acme</a><br><a href="https://beta.com">Beta</a></p>
        """
        let parsed = ShowNotesParser.parse(html)
        #expect(parsed.descriptionText == "An overview of Roman fiscal policy.")
        let sponsors = try #require(parsed.sponsors)
        let sponsorsText = try #require(parsed.sponsorsText)
        #expect(sponsorsText == "Sponsors:\nAcme\nBeta")
        #expect(links(in: sponsors).contains { $0.text == "Acme" && $0.url == "https://acme.com" })
        #expect(links(in: sponsors).contains { $0.text == "Beta" && $0.url == "https://beta.com" })

        let mixed = """
        <p>Sponsors:<br>- Acme https://acme.com<br>Read our companion article at <a href="https://example.org/rome">example.org/rome</a>.</p>
        """
        let parsedMixed = ShowNotesParser.parse(mixed)
        #expect(parsedMixed.descriptionText == "Read our companion article at example.org/rome.")
        let mixedSponsors = try #require(parsedMixed.sponsorsText)
        #expect(mixedSponsors == "Sponsors:\n- Acme https://acme.com")
    }

    @Test("Single-newline ad-network disclosures split off from prose without dropping the episode paragraph")
    func singleNewlineDisclosures() throws {
        let raw = """
        An interview on European monetary policy and central banks.
        See omnystudio.com/listener for privacy information.
        Hosted on Acast. See acast.com/privacy for more information.
        """
        let parsed = ShowNotesParser.parse(raw)
        #expect(parsed.descriptionText == "An interview on European monetary policy and central banks.")
        let sponsorsText = try #require(parsed.sponsorsText)
        #expect(sponsorsText.contains("omnystudio.com/listener"))
        #expect(sponsorsText.contains("acast.com/privacy"))
    }

    @Test("Audio sponsor hints trim matching sponsor promos without trimming plain episode prose about the same company")
    func sponsorHintsRequirePromoContext() throws {
        let hints = ShowNotesParser.sponsorHints(from: [
            SkipSegment(startSeconds: 60, endSeconds: 120, kind: .sponsor, label: "Factor Meals, Midroll"),
            SkipSegment(startSeconds: 0, endSeconds: 15, kind: .intro, label: "Intro"),
        ])
        let raw = """
        Today we analyze Factor Meals and how cold-chain logistics scaled after 2022.

        Check out Factor Meals at https://factormeals.com/pod for fresh dinners delivered weekly.
        """
        let parsed = ShowNotesParser.parse(raw, sponsorHints: hints)
        #expect(parsed.descriptionText == "Today we analyze Factor Meals and how cold-chain logistics scaled after 2022.")
        let sponsorsText = try #require(parsed.sponsorsText)
        #expect(sponsorsText.contains("https://factormeals.com/pod"))
    }

    @Test("Notes made entirely of sponsor copy keep their text in the main description instead of leaving it blank, and disabling sponsor trimming preserves everything")
    func fallbacksAndUntrimmedMode() {
        let onlySponsor = "This episode is sponsored by Acme. Visit https://acme.com/pod and use code ACME for 20% off."
        let fallback = ShowNotesParser.parse(onlySponsor)
        #expect(fallback.descriptionText == onlySponsor)
        #expect(fallback.sponsors == nil)

        let audiobook = """
        An unabridged history of Rome.

        Sponsored by the Humanities Foundation. Visit https://example.org/rome for companion maps.
        """
        let untrimmed = ShowNotesParser.parse(audiobook, trimSponsors: false)
        #expect(untrimmed.sponsors == nil)
        #expect(untrimmed.descriptionText.contains("Humanities Foundation"))
        #expect(links(in: untrimmed.description).contains { $0.url == "https://example.org/rome" })
    }
}
