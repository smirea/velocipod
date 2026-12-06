import Foundation

extension ShowNotesParser {
    private enum SponsorHeaderKind {
        case none
        case weak
        case strong
    }

    private static let genericHintLabels: Set<String> = [
        "ad", "ads", "sponsor", "sponsors", "midroll", "mid-roll", "preroll", "pre-roll",
        "postroll", "post-roll", "intro", "outro", "promo", "promotion", "commercial",
        "network promo", "house ad", "podcast promo", "self-promo", "self promo",
        "read", "host read", "host-read", "dynamic ad", "ad break", "ad read",
        "unknown", "other", "break",
    ]

    static func normalizeSponsorHints(_ rawHints: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for raw in rawHints {
            for piece in raw.components(separatedBy: CharacterSet(charactersIn: ",;|")) {
                for sub in piece.components(separatedBy: " / ") {
                    let cleaned = sub
                        .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                        .lowercased()
                    guard cleaned.count >= 4, !genericHintLabels.contains(cleaned), seen.insert(cleaned).inserted else {
                        continue
                    }
                    out.append(cleaned)
                }
            }
        }
        return out
    }

    /// Splits a single block that mixes episode prose and sponsor/disclosure lines separated by single `\n`
    /// while leaving cohesive blocks (such as `OR Support Here:\nBitcoin: ...`) joined with their single `\n`.
    static func splitMixedMultilineBlocks(_ blocks: [Block], hints: [String]) -> [Block] {
        var result: [Block] = []
        for block in blocks {
            guard block.kind != .separator, block.plainText.contains("\n") else {
                result.append(block)
                continue
            }
            let lines = splitSpansIntoLines(block.spans).filter { !$0.isEmpty }
            guard lines.count > 1 else {
                result.append(block)
                continue
            }

            let lineBlocks = lines.enumerated().map { idx, spans in
                Block(kind: idx == 0 ? block.kind : .paragraph, spans: mergeAdjacentSpans(spans))
            }

            let wholeIsStandaloneSponsor = isStandaloneSponsorBlock(block, hints: hints)
            let hasStructuralBoundary = lineBlocks.contains { line in
                isAdDisclosure(line.plainText)
                    || sponsorSectionHeaderKind(line) != .none
                    || isNonSponsorSectionHeader(line.plainText)
                    || isTimestampLine(line.plainText)
            }
            let hasTrailingStandalonePromo = !wholeIsStandaloneSponsor && lineBlocks.dropFirst().contains { line in
                isStandaloneSponsorBlock(line, hints: hints)
            }
            guard hasStructuralBoundary || hasTrailingStandalonePromo else {
                result.append(block)
                continue
            }

            let classified = classifySequence(lineBlocks, hints: hints)
            let tags = classified.tags
            if tags.allSatisfy({ $0 == tags[0] }) {
                if tags[0] {
                    result.append(Block(
                        kind: block.kind,
                        spans: block.spans,
                        preclassifiedSponsor: true,
                        opensSponsorSection: classified.endedInSponsorSection
                    ))
                } else {
                    result.append(block)
                }
                continue
            }

            var groups: [(kind: BlockKind, lines: [[Span]], isSponsor: Bool)] = []
            var groupLines: [[Span]] = [lines[0]]
            var groupKind = block.kind
            var groupTag = tags[0]
            for idx in 1..<lines.count {
                if tags[idx] == groupTag {
                    groupLines.append(lines[idx])
                } else {
                    groups.append((groupKind, groupLines, groupTag))
                    groupLines = [lines[idx]]
                    groupKind = .paragraph
                    groupTag = tags[idx]
                }
            }
            groups.append((groupKind, groupLines, groupTag))

            for (groupIdx, group) in groups.enumerated() {
                let isLast = groupIdx == groups.count - 1
                result.append(Block(
                    kind: group.kind,
                    spans: joinLines(group.lines),
                    preclassifiedSponsor: group.isSponsor,
                    opensSponsorSection: group.isSponsor && isLast && classified.endedInSponsorSection
                ))
            }
        }
        return result
    }

    static func partitionBlocks(_ blocks: [Block], hints: [String]) -> (description: [Block], sponsors: [Block]) {
        let isSponsor = classifySequence(blocks, hints: hints).tags
        var description: [Block] = []
        var sponsors: [Block] = []
        for (block, sponsor) in zip(blocks, isSponsor) {
            if sponsor {
                sponsors.append(block)
            } else {
                description.append(block)
            }
        }
        return (description, sponsors)
    }

    static func cleanSeparators(_ blocks: [Block]) -> [Block] {
        var trimmed = blocks
        while trimmed.first?.kind == .separator { trimmed.removeFirst() }
        while trimmed.last?.kind == .separator { trimmed.removeLast() }
        var out: [Block] = []
        for block in trimmed {
            if block.kind == .separator, out.last?.kind == .separator { continue }
            out.append(block)
        }
        return out
    }

    private static func classifySequence(
        _ blocks: [Block],
        hints: [String]
    ) -> (tags: [Bool], endedInSponsorSection: Bool) {
        var result = Array(repeating: false, count: blocks.count)
        var inSponsorSection = false
        var consumedListItems = false
        var consumedBullets = false

        var idx = 0
        while idx < blocks.count {
            let block = blocks[idx]
            if block.kind == .separator {
                inSponsorSection = false
                consumedListItems = false
                consumedBullets = false
                idx += 1
                continue
            }

            if block.preclassifiedSponsor {
                result[idx] = true
                inSponsorSection = block.opensSponsorSection
                consumedListItems = false
                let lastLine = block.plainText.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
                consumedBullets = block.opensSponsorSection && startsWithBulletPrefix(lastLine)
                idx += 1
                continue
            }

            let text = block.plainText

            if isAdDisclosure(text) {
                result[idx] = true
                inSponsorSection = false
                consumedListItems = false
                consumedBullets = false
                idx += 1
                continue
            }

            if isNonSponsorSectionHeader(text) || isTimestampLine(text) {
                inSponsorSection = false
                consumedListItems = false
                consumedBullets = false
                idx += 1
                continue
            }

            let headerKind = sponsorSectionHeaderKind(block)
            if headerKind == .strong {
                result[idx] = true
                inSponsorSection = true
                consumedListItems = false
                consumedBullets = false
                idx += 1
                continue
            }
            if headerKind == .weak {
                let nextQualifies = (idx + 1 < blocks.count)
                    && isSponsorSectionItem(
                        blocks[idx + 1],
                        consumedListItems: false,
                        consumedBullets: false,
                        hints: hints
                    )
                if nextQualifies {
                    result[idx] = true
                    inSponsorSection = true
                    consumedListItems = false
                    consumedBullets = false
                    idx += 1
                    continue
                }
            }

            if inSponsorSection {
                if isSponsorSectionItem(
                    block,
                    consumedListItems: consumedListItems,
                    consumedBullets: consumedBullets,
                    hints: hints
                ) {
                    result[idx] = true
                    if block.kind == .listItem { consumedListItems = true }
                    if startsWithBullet(block) { consumedBullets = true }
                    idx += 1
                    continue
                }
                inSponsorSection = false
                consumedListItems = false
                consumedBullets = false
            }

            if isStandaloneSponsorBlock(block, hints: hints) {
                result[idx] = true
                if firstLineOrTrimmed(text).hasSuffix(":"), text.count <= 140 {
                    inSponsorSection = true
                    consumedListItems = false
                    consumedBullets = false
                }
            }

            idx += 1
        }

        return (result, inSponsorSection)
    }

    private static func blockHasLink(_ block: Block) -> Bool {
        block.hasExplicitLink || !detectPlainTextLinks(in: block.plainText).isEmpty
    }

    private static func startsWithBullet(_ block: Block) -> Bool {
        block.kind == .listItem || startsWithBulletPrefix(block.plainText)
    }

    private static func firstLineOrTrimmed(_ text: String) -> String {
        let first = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? text
        return first.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripHeaderDecorations(_ line: String) -> String {
        let decorators = CharacterSet(charactersIn: "*_-—–=~•·▪▸👉🔹🔸🎙️🎧📢📣💸💰✨ ")
        return line.trimmingCharacters(in: decorators)
    }

    private static func isTimestampLine(_ text: String) -> Bool {
        let first = firstLineOrTrimmed(text)
        return matches(#"^[\s•*\-–—]*[(\[]?(?:\d{1,2}:)?\d{1,2}:\d{2}[)\]]?(?:\s|$|[-–—:|])"#, in: first)
    }

    private static func isNonSponsorSectionHeader(_ text: String) -> Bool {
        let first = stripHeaderDecorations(firstLineOrTrimmed(text))
        guard !first.isEmpty, first.count <= 90, !text.contains("\n") || first.hasSuffix(":") else { return false }
        return matches(
            #"^(?:timestamps?|chapters?|links?(?:\s+(?:from|mentioned|in)\b.{0,40})?|show\s+notes?|episode\s+notes?|topics?(?:\s+covered)?|outline|resources?|references?|reading\s+list|further\s+reading|mentioned(?:\s+in\s+this\s+episode)?|guest(?:\s+(?:links?|info|bio))?|about\s+(?:the\s+)?(?:guest|episode|show|host|us|[A-Za-z0-9'’.-]+)|find\s+.{1,40}\s+on\s+social\s+media|follow\s+(?:us|the\s+(?:show|guest)|.{1,40})|connect\s+with\s+.{1,40}|social\s+media|credits?|transcript):?$"#,
            in: first
        )
    }

    private static func isAdDisclosure(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 360 else { return false }
        return matches(
            #"learn\s+more\s+about\s+your\s+ad[- ]?choices|megaphone\.fm/adchoices|podcastchoices\.com/adchoices|omnystudio\.com/listener|acast\.com/privacy|art19\.com/privacy|simplecast\.com/privacy|(?:iheartpodcastnetwork\.com.*ad[- ]?choices)|(?:privacy\s+policy.*california\s+privacy\s+notice)|(?:california\s+privacy\s+notice.*privacy\s+policy)|^hosted\s+(?:on|by)\s+acast\b|^powered\s+by\s+(?:redcircle|firstory|pinecast|transistor)\b|^for\s+advertising\s+opportunities,?\s+visit\b"#,
            in: trimmed
        )
    }

    private static func sponsorSectionHeaderKind(_ block: Block) -> SponsorHeaderKind {
        let text = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 240, !text.contains("\n") else { return .none }
        let clean = stripHeaderDecorations(text)
        guard !clean.isEmpty else { return .none }

        if matches(
            #"^(?:our\s+|today['’]s\s+|this\s+episode['’]s\s+|episode\s+|show\s+|podcast\s+)?(?:sponsors?|advertisers?|sponsor\s+links?|sponsor\s+offers?|sponsor\s+deals?|sponsors?\s*(?:&|and)\s*deals?|deals?\s*(?:&|and)\s*sponsors?|promo\s+codes?|discount\s+codes?):?$"#,
            in: clean
        ) {
            return .strong
        }

        if matches(
            #"^(?:(?:this|today['’]s)\s+(?:episode|podcast|show)\s+is\s+|episode\s+)?(?:proudly\s+|generously\s+)?(?:sponsored|presented|brought\s+to\s+you)\s+by:?$"#,
            in: clean
        ) {
            return .strong
        }

        if clean.hasSuffix(":"), matches(
            #"(?:thanks?(?:\s+you)?\s+to\s+(?:our|the|today['’]s)\s+sponsors?|sponsors?\s+below|following\s+sponsors?|check\s+out\s+(?:our|today['’]s)\s+sponsors?|support\s+(?:our|today['’]s)\s+sponsors?|visit\s+(?:our|today['’]s)\s+sponsors?|(?:this|today['’]s)\s+(?:episode|podcast|show)\s+is\s+(?:proudly\s+|generously\s+)?(?:sponsored|brought\s+to\s+you)\s+by|brought\s+to\s+you\s+by\s+(?:our|the)\s+sponsors?)"#,
            in: clean
        ) {
            return .strong
        }

        if clean.hasSuffix(":"), matches(
            #"^(?:(?:or\s+)?support\s+(?:the\s+(?:show|podcast)|us|our\s+(?:show|podcast|work)|(?!(?:for|of|from|to|in)\b)[A-Za-z0-9'’.-]+(?:\s+[A-Za-z0-9'’.-]+){0,2})(?:\s+here)?|how\s+to\s+support(?:\s+(?:us|the\s+(?:show|podcast)))?|ways\s+to\s+support(?:\s+(?:us|the\s+(?:show|podcast)))?|(?:official\s+)?(?:shop\s+)?merch(?:andise)?):$"#,
            in: clean
        ) {
            return .strong
        }

        if matches(
            #"^(?:(?:our\s+|today['’]s\s+|episode\s+|show\s+)?partners?|offers?|deals?|discounts?|support\s+(?:us|the\s+(?:show|podcast))|membership|become\s+a\s+member):?$"#,
            in: clean
        ) {
            return .weak
        }

        return .none
    }

    private static func isSponsorSectionItem(
        _ block: Block,
        consumedListItems: Bool,
        consumedBullets: Bool,
        hints: [String]
    ) -> Bool {
        guard block.kind != .separator else { return false }
        let text = block.plainText
        if isNonSponsorSectionHeader(text) || isTimestampLine(text) { return false }
        if isAdDisclosure(text) || isStandaloneSponsorBlock(block, hints: hints) { return true }

        if startsWithBullet(block) {
            return text.count <= 500
        }

        // Once a sponsor header has emitted bulleted or `<li>` items, a plain paragraph ends the list.
        if consumedListItems || consumedBullets {
            return false
        }

        guard text.count <= 450 else { return false }

        if blockHasLink(block) || matchesHint(text, hints: hints) {
            return true
        }

        if matches(
            #"^(?:bitcoin|btc|eth|ethereum|paypal|venmo|cash\s*app|patreon|substack|ko-fi|buy\s+me\s+a\s+coffee)\s*:"#,
            in: text
        ) {
            return true
        }

        return matches(#"^[A-Za-z0-9][A-Za-z0-9 &.'’+/™®-]{1,40}\s*(?::|—|–| - )\s+\S"#, in: text)
            && hasPromoCue(text)
    }

    private static func isStandaloneSponsorBlock(_ block: Block, hints: [String]) -> Bool {
        let text = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        let hasLink = blockHasLink(block)

        if text.count <= 650, matches(
            #"^(?:(?:this|today['’]s)\s+(?:episode|podcast|show)\s+is\s+|episode\s+)?(?:proudly\s+|generously\s+)?(?:sponsored|brought\s+to\s+you)\s+by\b"#,
            in: text
        ) {
            return true
        }
        if text.count <= 360,
           hasLink || matches(#"^(?:this|today['’]s)\s+(?:episode|podcast|show)\s+is\s+"#, in: text),
           matches(#"^(?:(?:this|today['’]s)\s+(?:episode|podcast|show)\s+is\s+)?(?:proudly\s+|generously\s+)?presented\s+by\b"#, in: text) {
            return true
        }
        if text.count <= 500, matches(
            #"^(?:special\s+|big\s+|huge\s+)?thanks?(?:\s+you)?\s+to\s+(?:our|today['’]s)\s+(?:sponsors?|partners?)\b|\bfor\s+sponsoring\s+(?:this|today['’]s)\s+(?:episode|podcast|show)\b"#,
            in: text
        ) {
            return true
        }

        if text.count <= 360, matches(
            #"^advertise\s+(?:on|with)\b|\b(?:interested\s+in\s+|want\s+to\s+|to\s+)?advertis(?:e|ing)\s+(?:on|with)\s+(?:this|the|our)\s+(?:podcast|show|network)\b|\bfor\s+(?:sponsorship|advertising|ad)\s+(?:inquiries|enquiries|opportunities)\b"#,
            in: text
        ) {
            return true
        }
        if text.count <= 360, hasLink, matches(
            #"\b(?:sponsor(?:ship)?|advertising)\s+(?:inquiries|enquiries)\b|\benquire\s+at\s+\S+@"#,
            in: text
        ) {
            return true
        }

        if text.count <= 300, matches(
            #"^(?:shop|buy|get|grab|check\s+out|order)\s+(?:our\s+|official\s+|the\s+)?(?:[A-Za-z0-9'’.-]+\s+)?merch(?:andise)?\b"#,
            in: text
        ) {
            return true
        }
        if text.count <= 260, hasLink, matches(#"\b(?:official\s+)?merch(?:andise)?\s+(?:store|shop|here)\b"#, in: text) {
            return true
        }

        if text.count <= 360,
           hasLink || firstLineOrTrimmed(text).hasSuffix(":") || matches(#"\b(?:patreon|substack|bitcoin|btc|paypal|venmo|ko-fi|supercast|member|donate|crypto|cash\s*app)\b"#, in: text),
           matches(
               #"^(?:or\s+)?support\s+(?:the\s+(?:show|podcast)|us|our\s+(?:show|podcast|work)|(?!(?:for|of|from|to|in|is|was|are|were|has|have|had)\b)[A-Za-z0-9'’.-]+(?:\s+[A-Za-z0-9'’.-]+){0,2})\s*(?:here\b|on\b|at\b|via\b|by\b|:)"#,
               in: text
           ) {
            return true
        }
        if text.count <= 360,
           hasLink || matches(#"\b(?:substack|patreon|supercast|supporting\s+cast|locals|ad[- ]?free|bonus\s+(?:episodes?|content))\b"#, in: text),
           matches(
               #"^(?:join|become)\s+(?:our|a|the|us\s+on)\s+(?:exclusive\s+|paid\s+|premium\s+|bonus\s+)?(?:[A-Za-z0-9'’.-]+\s+){0,2}(?:member(?:ship)?|subscriber|community|club|patreon|substack|supercast|supporting\s+cast|locals)\b"#,
               in: text
           ) {
            return true
        }
        if text.count <= 320, hasLink, matches(
            #"\b(?:ad[- ]?free\s+(?:episodes?|listening|feed|version)|unlock\s+(?:bonus|ad[- ]?free)|become\s+a\s+(?:paid\s+)?(?:member|subscriber|patron)|support\s+(?:us|the\s+show|this\s+podcast)\s+(?:on|at|via))\b"#,
            in: text
        ) {
            return true
        }
        if text.count <= 260,
           hasLink || matches(#"\b(?:bitcoin|btc|paypal|venmo|patreon|ko-fi)\b"#, in: text),
           matches(#"^(?:donate|tip\s+us|buy\s+us\s+a\s+coffee)\b"#, in: text) {
            return true
        }

        if text.count <= 450, hasLink, matches(
            #"\b(?:use\s+(?:promo\s+|offer\s+|discount\s+|coupon\s+)?code|promo\s+code|offer\s+code|discount\s+code|coupon\s+code|\d{1,2}%\s+off|\$\d+\s+off|get\s+(?:up\s+to\s+)?(?:\d{1,2}%|\$\d+)\s+off|save\s+(?:up\s+to\s+)?(?:\d{1,2}%|\$\d+)|free\s+\d+[- ]?(?:day|week|month|year)\s+trial)\b"#,
            in: text
        ) {
            return true
        }
        if text.count <= 300, matches(#"\buse\s+(?:promo|offer|discount|coupon)\s+code\s+[A-Za-z0-9]{2,}\b"#, in: text) {
            return true
        }

        // Audio-detected sponsor labels require link, bullet, or promo cues so prose discussing a company stays intact.
        if text.count <= 450, matchesHint(text, hints: hints), (hasLink || startsWithBullet(block) || hasPromoCue(text)) {
            return true
        }

        return false
    }

    private static func hasPromoCue(_ text: String) -> Bool {
        matches(
            #"\b(?:code|promo|discount|offer|off|free\s+trial|trial|visit|go\s+to|head\s+to|save\s+(?:\$|\d)|shop|get\s+(?:\d|%|\$|your)|try\s+\w+|sponsor|partner|sign\s+up|order)\b"#,
            in: text
        )
    }

    private static func matchesHint(_ text: String, hints: [String]) -> Bool {
        guard !hints.isEmpty else { return false }
        let lowered = text.lowercased()
        for hint in hints {
            guard lowered.contains(hint) else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: hint)
            if matches(#"(?<![a-z0-9])\#(escaped)(?![a-z0-9])"#, in: lowered) {
                return true
            }
        }
        return false
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
