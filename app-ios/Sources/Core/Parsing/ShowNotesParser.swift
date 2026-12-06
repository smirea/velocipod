import Foundation
import Synchronization

struct ParsedShowNotes: Hashable, Sendable {
    let description: AttributedString
    let descriptionText: String
    let sponsors: AttributedString?
    let sponsorsText: String?

    var isEmpty: Bool {
        descriptionText.isEmpty && (sponsorsText?.isEmpty ?? true)
    }

    var hasSponsors: Bool {
        sponsors != nil && !(sponsorsText?.isEmpty ?? true)
    }
}

/// Parses sanitized RSS HTML or plain-text show notes into clickable `AttributedString` sections,
/// splitting podcast ads, sponsor blocks, self-promo CTAs, and ad-network disclosures into a separate
/// section that views can collapse below the episode description.
enum ShowNotesParser {
    struct Span: Hashable, Sendable {
        var text: String
        var url: URL?
    }

    enum BlockKind: Hashable, Sendable {
        case paragraph
        case listItem
        case heading
        case separator
    }

    struct Block: Hashable, Sendable {
        var kind: BlockKind
        var spans: [Span]
        var preclassifiedSponsor: Bool = false
        var opensSponsorSection: Bool = false

        var plainText: String {
            spans.map(\.text).joined()
        }

        var hasExplicitLink: Bool {
            spans.contains { $0.url != nil }
        }
    }

    private static let linkDetectorLock = Mutex<NSDataDetector?>(
        try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    )

    static func plainText(_ raw: String) -> String {
        let blocks = parseBlocks(raw).filter { $0.kind != .separator }
        return joinPlainText(blocks)
    }

    static func sponsorHints(from segments: [SkipSegment]) -> [String] {
        segments.compactMap { segment in
            guard segment.kind == .ad || segment.kind == .sponsor else { return nil }
            guard let label = segment.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else {
                return nil
            }
            return label
        }
    }

    static func parse(
        _ raw: String,
        trimSponsors: Bool = true,
        sponsorHints: [String] = []
    ) -> ParsedShowNotes {
        let parsedBlocks = parseBlocks(raw)
        guard !parsedBlocks.isEmpty else {
            return ParsedShowNotes(description: AttributedString(), descriptionText: "", sponsors: nil, sponsorsText: nil)
        }

        let normalizedHints = normalizeSponsorHints(sponsorHints)
        let blocks = trimSponsors ? splitMixedMultilineBlocks(parsedBlocks, hints: normalizedHints) : parsedBlocks

        if !trimSponsors {
            let visible = cleanSeparators(blocks)
            return ParsedShowNotes(
                description: buildAttributedString(from: visible),
                descriptionText: joinPlainText(visible),
                sponsors: nil,
                sponsorsText: nil
            )
        }

        let (rawDescription, rawSponsors) = partitionBlocks(blocks, hints: normalizedHints)
        let descriptionBlocks = cleanSeparators(rawDescription)
        let sponsorBlocks = cleanSeparators(rawSponsors)

        // Never leave the main description blank when the raw notes had content.
        if descriptionBlocks.isEmpty {
            let allVisible = cleanSeparators(blocks)
            return ParsedShowNotes(
                description: buildAttributedString(from: allVisible),
                descriptionText: joinPlainText(allVisible),
                sponsors: nil,
                sponsorsText: nil
            )
        }

        let descriptionAttr = buildAttributedString(from: descriptionBlocks)
        let descriptionPlain = joinPlainText(descriptionBlocks)
        if sponsorBlocks.isEmpty {
            return ParsedShowNotes(
                description: descriptionAttr,
                descriptionText: descriptionPlain,
                sponsors: nil,
                sponsorsText: nil
            )
        }

        return ParsedShowNotes(
            description: descriptionAttr,
            descriptionText: descriptionPlain,
            sponsors: buildAttributedString(from: sponsorBlocks),
            sponsorsText: joinPlainText(sponsorBlocks)
        )
    }

    private static let blockTags: Set<String> = [
        "p", "div", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6",
        "ul", "ol", "section", "article", "header", "footer", "table", "tr",
    ]
    private static let headingTags: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]
    private static let ignoredContentTags: Set<String> = ["script", "style"]

    private static func parseBlocks(_ raw: String) -> [Block] {
        guard !raw.isEmpty else { return [] }
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var blocks: [Block] = []
        var currentSpans: [Span] = []
        var currentKind: BlockKind = .paragraph
        var inListItem = false
        var activeLinkURL: URL?

        func flushCurrent() {
            guard !currentSpans.isEmpty else { return }
            blocks.append(contentsOf: finalizeBlock(kind: currentKind, spans: currentSpans))
            currentSpans = []
            currentKind = inListItem ? .listItem : .paragraph
        }

        func appendText(_ chunk: String, url: URL?) {
            guard !chunk.isEmpty else { return }
            if let last = currentSpans.last, last.url == url {
                currentSpans[currentSpans.count - 1].text.append(chunk)
            } else {
                currentSpans.append(Span(text: chunk, url: url))
            }
        }

        var index = normalized.startIndex
        let end = normalized.endIndex

        while index < end {
            guard let lt = normalized[index...].firstIndex(of: "<") else {
                appendText(decodeHTMLEntities(String(normalized[index..<end])), url: activeLinkURL)
                break
            }

            if lt > index {
                appendText(decodeHTMLEntities(String(normalized[index..<lt])), url: activeLinkURL)
            }

            if normalized[lt...].hasPrefix("<!--") {
                if let commentEnd = normalized[lt...].range(of: "-->") {
                    index = commentEnd.upperBound
                } else {
                    break
                }
                continue
            }

            // Only treat `<` as markup when followed by `/`, `!`, or an ASCII letter so `2 < 3` survives.
            let afterLt = normalized.index(after: lt)
            guard afterLt < end else {
                appendText("<", url: activeLinkURL)
                break
            }
            let lead = normalized[afterLt]
            guard lead == "/" || lead == "!" || (lead.isASCII && lead.isLetter) else {
                appendText("<", url: activeLinkURL)
                index = afterLt
                continue
            }

            guard let gt = findTagEnd(in: normalized, from: lt) else {
                // Truncated tag at the 16 KB RSS summary cap: drop incomplete markup rather than leaking raw HTML.
                break
            }

            let rawTag = String(normalized[afterLt..<gt]).trimmingCharacters(in: .whitespacesAndNewlines)
            index = normalized.index(after: gt)

            guard !rawTag.isEmpty, !rawTag.hasPrefix("!") else { continue }

            let isClosing = rawTag.hasPrefix("/")
            let body = isClosing ? String(rawTag.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) : rawTag
            let isSelfClosing = !isClosing && body.hasSuffix("/")
            let cleanBody = isSelfClosing ? String(body.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) : body

            let nameEnd = cleanBody.firstIndex(where: { $0.isWhitespace || $0 == "/" }) ?? cleanBody.endIndex
            let tagName = cleanBody[..<nameEnd].lowercased()
            let attrs = nameEnd < cleanBody.endIndex ? String(cleanBody[nameEnd...]) : ""

            if !isClosing && !isSelfClosing && ignoredContentTags.contains(tagName) {
                if let closeRange = normalized[index...].range(of: "</\(tagName)", options: .caseInsensitive),
                   let closeEnd = findTagEnd(in: normalized, from: closeRange.lowerBound) {
                    index = normalized.index(after: closeEnd)
                } else {
                    break
                }
                continue
            }

            switch tagName {
            case "br":
                appendText("\n", url: nil)
            case "hr":
                flushCurrent()
                blocks.append(Block(kind: .separator, spans: []))
            case "a":
                if isClosing {
                    activeLinkURL = nil
                } else if !isSelfClosing {
                    activeLinkURL = extractHref(from: attrs).flatMap(normalizeHrefURL)
                }
            case "li":
                if isClosing {
                    flushCurrent()
                    inListItem = false
                    currentKind = .paragraph
                    activeLinkURL = nil
                } else {
                    flushCurrent()
                    inListItem = true
                    currentKind = .listItem
                }
            default:
                if blockTags.contains(tagName) {
                    flushCurrent()
                    if isClosing {
                        currentKind = inListItem ? .listItem : .paragraph
                        activeLinkURL = nil
                    } else if headingTags.contains(tagName) {
                        currentKind = .heading
                    } else if !inListItem {
                        currentKind = .paragraph
                    }
                }
            }
        }

        flushCurrent()
        return blocks
    }

    private static func findTagEnd(in text: String, from lt: String.Index) -> String.Index? {
        var quote: Character?
        var i = text.index(after: lt)
        while i < text.endIndex {
            let ch = text[i]
            if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == ">" {
                return i
            }
            i = text.index(after: i)
        }
        return nil
    }

    private static func extractHref(from attrs: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?:^|\s)href\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#,
            options: .caseInsensitive
        ) else { return nil }
        let ns = attrs as NSString
        guard let match = regex.firstMatch(in: attrs, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        for group in 1...3 {
            let range = match.range(at: group)
            if range.location != NSNotFound {
                return decodeHTMLEntities(ns.substring(with: range)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static func normalizeHrefURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate: String
        if trimmed.hasPrefix("//") {
            candidate = "https:\(trimmed)"
        } else if trimmed.lowercased().hasPrefix("www.") {
            candidate = "https://\(trimmed)"
        } else {
            candidate = trimmed
        }
        let allowed = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "#%:/?@!$&'()*+,;="))
        guard let url = URL(string: candidate)
            ?? candidate.addingPercentEncoding(withAllowedCharacters: allowed).flatMap(URL.init(string:)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "mailto"
        else {
            return nil
        }
        if scheme == "http" || scheme == "https" {
            guard let host = url.host, !host.isEmpty else { return nil }
        }
        return url
    }

    private static let namedEntities: [String: String] = [
        "nbsp": " ", "amp": "&", "lt": "<", "gt": ">",
        "quot": "\"", "apos": "'",
        "mdash": "—", "ndash": "–", "hellip": "…",
        "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“",
        "bull": "•", "middot": "·", "copy": "©", "reg": "®", "trade": "™",
        "times": "×", "shy": "", "zwnj": "", "zwj": "",
    ]

    private static func decodeHTMLEntities(_ text: String) -> String {
        let base = text.replacingOccurrences(of: "\u{00A0}", with: " ")
        guard base.contains("&"),
              let regex = try? NSRegularExpression(pattern: #"&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);"#)
        else {
            return base
        }
        let ns = base as NSString
        let matches = regex.matches(in: base, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return base }

        var result = ""
        result.reserveCapacity(base.count)
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                result.append(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }
            let body = ns.substring(with: match.range(at: 1))
            let decoded: String?
            if body.hasPrefix("#") {
                let value = body.dropFirst()
                let code: UInt32? = if value.hasPrefix("x") || value.hasPrefix("X") {
                    UInt32(value.dropFirst(), radix: 16)
                } else {
                    UInt32(value, radix: 10)
                }
                decoded = code.flatMap(UnicodeScalar.init).map(String.init)
            } else {
                decoded = namedEntities[body.lowercased()]
            }
            result.append(decoded ?? ns.substring(with: match.range))
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            result.append(ns.substring(with: NSRange(location: cursor, length: ns.length - cursor)))
        }
        return result
    }

    private static func finalizeBlock(kind: BlockKind, spans: [Span]) -> [Block] {
        let splitParagraphs = splitSpansOnBlankLines(spans)
        var out: [Block] = []
        for (offset, rawSpans) in splitParagraphs.enumerated() {
            let normalizedSpans = normalizeSpansWhitespace(rawSpans)
            guard !normalizedSpans.isEmpty else { continue }
            let joined = normalizedSpans.map(\.text).joined()
            if isTextSeparator(joined) {
                out.append(Block(kind: .separator, spans: []))
                continue
            }
            let resolvedKind: BlockKind = offset == 0 ? kind : .paragraph
            var finalSpans = normalizedSpans
            if resolvedKind == .listItem, !startsWithBulletPrefix(joined) {
                finalSpans.insert(Span(text: "• ", url: nil), at: 0)
            }
            out.append(Block(kind: resolvedKind, spans: mergeAdjacentSpans(finalSpans)))
        }
        return out
    }

    private static func splitSpansOnBlankLines(_ spans: [Span]) -> [[Span]] {
        let lines = splitSpansIntoLines(spans)
        var groups: [[Span]] = []
        var current: [[Span]] = []

        for line in lines {
            let lineText = line.map(\.text).joined().trimmingCharacters(in: .whitespaces)
            if lineText.isEmpty {
                if !current.isEmpty {
                    groups.append(joinLines(current))
                    current = []
                }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty {
            groups.append(joinLines(current))
        }
        return groups
    }

    static func splitSpansIntoLines(_ spans: [Span]) -> [[Span]] {
        var lines: [[Span]] = [[]]
        for span in spans {
            let parts = span.text.split(separator: "\n", omittingEmptySubsequences: false)
            for (idx, part) in parts.enumerated() {
                if idx > 0 { lines.append([]) }
                if !part.isEmpty {
                    lines[lines.count - 1].append(Span(text: String(part), url: span.url))
                }
            }
        }
        return lines
    }

    static func joinLines(_ lines: [[Span]]) -> [Span] {
        var result: [Span] = []
        for (idx, line) in lines.enumerated() {
            if idx > 0 { result.append(Span(text: "\n", url: nil)) }
            result.append(contentsOf: line)
        }
        return mergeAdjacentSpans(result)
    }

    private static func normalizeSpansWhitespace(_ spans: [Span]) -> [Span] {
        let lines = splitSpansIntoLines(spans)
        var cleanedLines: [[Span]] = []
        for line in lines {
            var pieces: [Span] = []
            for span in line {
                let collapsed = collapseHorizontalSpaces(span.text)
                guard !collapsed.isEmpty else { continue }
                if let url = span.url {
                    // Pull boundary spaces outside link runs so link tinting stays tight on the label.
                    let hadLeading = collapsed.first == " "
                    let hadTrailing = collapsed.last == " "
                    let inner = collapsed.trimmingCharacters(in: .whitespaces)
                    if inner.isEmpty {
                        pieces.append(Span(text: " ", url: nil))
                    } else {
                        if hadLeading { pieces.append(Span(text: " ", url: nil)) }
                        pieces.append(Span(text: inner, url: url))
                        if hadTrailing { pieces.append(Span(text: " ", url: nil)) }
                    }
                } else {
                    pieces.append(Span(text: collapsed, url: nil))
                }
            }

            var deduped: [Span] = []
            for var piece in pieces {
                if deduped.last?.text.last == " ", piece.text.first == " " {
                    piece.text = String(piece.text.dropFirst())
                }
                if !piece.text.isEmpty { deduped.append(piece) }
            }
            while let first = deduped.first, first.text.first == " " {
                let trimmed = String(first.text.dropFirst())
                if trimmed.isEmpty { deduped.removeFirst() } else { deduped[0].text = trimmed }
            }
            while let last = deduped.last, last.text.last == " " {
                let trimmed = String(last.text.dropLast())
                if trimmed.isEmpty { deduped.removeLast() } else { deduped[deduped.count - 1].text = trimmed }
            }
            if !deduped.isEmpty { cleanedLines.append(deduped) }
        }
        return joinLines(cleanedLines)
    }

    private static func collapseHorizontalSpaces(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var sawSpace = false
        for ch in text {
            if ch == " " || ch == "\t" {
                if !sawSpace {
                    out.append(" ")
                    sawSpace = true
                }
            } else {
                out.append(ch)
                sawSpace = false
            }
        }
        return out
    }

    static func mergeAdjacentSpans(_ spans: [Span]) -> [Span] {
        var merged: [Span] = []
        for span in spans where !span.text.isEmpty {
            if let last = merged.last, last.url == span.url {
                merged[merged.count - 1].text.append(span.text)
            } else {
                merged.append(span)
            }
        }
        return merged
    }

    private static func isTextSeparator(_ text: String) -> Bool {
        let stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard stripped.count >= 3 else { return false }
        let sepChars = CharacterSet(charactersIn: "-–—_*=~·• ")
        guard stripped.unicodeScalars.allSatisfy({ sepChars.contains($0) }) else { return false }
        return stripped.contains(where: { !$0.isWhitespace })
    }

    static func startsWithBulletPrefix(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("•")
            || trimmed.hasPrefix("- ")
            || trimmed.hasPrefix("– ")
            || trimmed.hasPrefix("— ")
            || trimmed.hasPrefix("* ")
            || trimmed.hasPrefix("▪ ")
            || trimmed.hasPrefix("▸ ")
            || trimmed.hasPrefix("→ ")
            || trimmed.hasPrefix("👉")
    }

    private static func separatorBetween(_ previous: Block, _ current: Block) -> String {
        previous.kind == .listItem && current.kind == .listItem ? "\n" : "\n\n"
    }

    private static func joinPlainText(_ blocks: [Block]) -> String {
        var out = ""
        for (idx, block) in blocks.enumerated() {
            if idx > 0 { out.append(separatorBetween(blocks[idx - 1], block)) }
            out.append(block.kind == .separator ? "———" : block.plainText)
        }
        return out
    }

    private static func buildAttributedString(from blocks: [Block]) -> AttributedString {
        var result = AttributedString()
        for (idx, block) in blocks.enumerated() {
            if idx > 0 {
                result.append(AttributedString(separatorBetween(blocks[idx - 1], block)))
            }
            if block.kind == .separator {
                result.append(AttributedString("———"))
                continue
            }
            for span in block.spans {
                if let url = span.url {
                    var segment = AttributedString(span.text)
                    segment.link = url
                    result.append(segment)
                } else {
                    result.append(linkifyPlainText(span.text))
                }
            }
        }
        return result
    }

    private static func linkifyPlainText(_ text: String) -> AttributedString {
        let detected = detectPlainTextLinks(in: text)
        guard !detected.isEmpty else { return AttributedString(text) }

        var result = AttributedString()
        var cursor = text.startIndex
        for hit in detected {
            guard hit.range.lowerBound >= cursor else { continue }
            if hit.range.lowerBound > cursor {
                result.append(AttributedString(String(text[cursor..<hit.range.lowerBound])))
            }
            var linked = AttributedString(String(text[hit.range]))
            linked.link = hit.url
            result.append(linked)
            cursor = hit.range.upperBound
        }
        if cursor < text.endIndex {
            result.append(AttributedString(String(text[cursor..<text.endIndex])))
        }
        return result
    }

    static func detectPlainTextLinks(in text: String) -> [(range: Range<String.Index>, url: URL)] {
        guard !text.isEmpty else { return [] }
        let matches: [NSTextCheckingResult] = linkDetectorLock.withLock { detector in
            guard let detector else { return [] }
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
            return detector.matches(in: text, options: [], range: nsRange)
        }
        guard !matches.isEmpty else { return [] }

        var results: [(Range<String.Index>, URL)] = []
        results.reserveCapacity(matches.count)

        for match in matches {
            guard let rawURL = match.url,
                  let range = Range(match.range, in: text),
                  let scheme = rawURL.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" || scheme == "mailto"
            else {
                continue
            }

            let trimmedRange = trimTrailingLinkPunctuation(in: text, range: range)
            guard !trimmedRange.isEmpty else { continue }
            let matchedText = String(text[trimmedRange])

            let resolvedURL: URL?
            if trimmedRange == range {
                if scheme == "http", !matchedText.lowercased().hasPrefix("http://") {
                    resolvedURL = upgradeToHTTPS(rawURL) ?? rawURL
                } else {
                    resolvedURL = rawURL
                }
            } else if scheme == "mailto" {
                let target = matchedText.lowercased().hasPrefix("mailto:") ? matchedText : "mailto:\(matchedText)"
                resolvedURL = normalizeHrefURL(target)
            } else if matchedText.lowercased().hasPrefix("http://") || matchedText.lowercased().hasPrefix("https://") {
                resolvedURL = normalizeHrefURL(matchedText)
            } else {
                resolvedURL = normalizeHrefURL("https://\(matchedText)")
            }

            if let resolvedURL {
                results.append((trimmedRange, resolvedURL))
            }
        }
        return results
    }

    private static func trimTrailingLinkPunctuation(in text: String, range: Range<String.Index>) -> Range<String.Index> {
        var upper = range.upperBound
        let trailingStopChars: Set<Character> = [".", ",", ";", ":", "!", "?", "'", "\"", "’", "”", "|", ">"]
        let pairs: [Character: Character] = [")": "(", "]": "[", "}": "{"]

        while upper > range.lowerBound {
            let prev = text.index(before: upper)
            let ch = text[prev]
            if trailingStopChars.contains(ch) {
                upper = prev
                continue
            }
            if let opener = pairs[ch] {
                let slice = text[range.lowerBound..<upper]
                let openCount = slice.reduce(0) { $0 + ($1 == opener ? 1 : 0) }
                let closeCount = slice.reduce(0) { $0 + ($1 == ch ? 1 : 0) }
                if closeCount > openCount {
                    upper = prev
                    continue
                }
            }
            break
        }
        return range.lowerBound..<upper
    }

    private static func upgradeToHTTPS(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "https"
        return components.url
    }
}
