import Foundation

struct OPMLPodcastImport: Hashable, Sendable {
    let feedURL: String
    let title: String
    let overcastId: String?
    let episodes: [OPMLEpisodeImport]
}

struct OPMLEpisodeImport: Hashable, Sendable {
    let enclosureURL: String
    let title: String
    let pubDate: Date?
    let played: Bool
    let progressSeconds: Double
    let userUpdatedDate: Date?
}

struct OPMLPlaylistImport: Hashable, Sendable {
    let title: String
    let smart: Bool
    let sorting: String?
    let includePodcastIds: [String]
    let priorityPodcastIds: [String]
}

struct OPMLImportResult: Hashable, Sendable {
    let podcasts: [OPMLPodcastImport]
    let playlists: [OPMLPlaylistImport]
}

/// Parses both standard podcast OPML files and Overcast's extended OPML export (including played state,
/// exact `progress` seconds, and smart playlist outlines).
enum OPMLParser {
    static func parse(_ data: Data) throws -> OPMLImportResult {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw parser.parserError ?? NSError(domain: "OPMLParser", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid OPML XML"])
        }
        return OPMLImportResult(podcasts: delegate.podcasts, playlists: delegate.playlists)
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var podcasts: [OPMLPodcastImport] = []
        var playlists: [OPMLPlaylistImport] = []

        private var activePodcast: (feedURL: String, title: String, overcastId: String?, episodes: [OPMLEpisodeImport])?
        private var podcastDepth = 0
        private var depth = 0

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attrs: [String: String]
        ) {
            depth += 1
            guard elementName.lowercased() == "outline" else { return }

            let type = attrs["type"]?.lowercased() ?? ""
            if type == "podcast-playlist" {
                let title = (attrs["title"] ?? attrs["text"] ?? "Playlist").trimmingCharacters(in: .whitespacesAndNewlines)
                let smart = attrs["smart"] == "1" || attrs["smart"]?.lowercased() == "true"
                let includes = (attrs["includePodcastIds"] ?? "")
                    .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let priorities = (attrs["priorityPodcastIds"] ?? "")
                    .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                playlists.append(OPMLPlaylistImport(
                    title: title,
                    smart: smart,
                    sorting: attrs["sorting"],
                    includePodcastIds: includes,
                    priorityPodcastIds: priorities
                ))
                return
            }

            if let xmlUrl = attrs["xmlUrl"], !xmlUrl.isEmpty {
                let title = (attrs["title"] ?? attrs["text"] ?? xmlUrl).trimmingCharacters(in: .whitespacesAndNewlines)
                activePodcast = (xmlUrl.trimmingCharacters(in: .whitespacesAndNewlines), title, attrs["overcastId"], [])
                podcastDepth = depth
                return
            }

            if type == "podcast-episode", var current = activePodcast, let enclosureUrl = attrs["enclosureUrl"], !enclosureUrl.isEmpty {
                let title = (attrs["title"] ?? attrs["text"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let played = attrs["played"] == "1" || attrs["played"]?.lowercased() == "true"
                let progress = Double(attrs["progress"] ?? "0") ?? 0
                let pubDate = attrs["pubDate"].flatMap(Self.parseDate)
                let updated = attrs["userUpdatedDate"].flatMap(Self.parseDate)
                current.episodes.append(OPMLEpisodeImport(
                    enclosureURL: enclosureUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                    title: title,
                    pubDate: pubDate,
                    played: played,
                    progressSeconds: max(0, progress),
                    userUpdatedDate: updated
                ))
                activePodcast = current
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if elementName.lowercased() == "outline", let current = activePodcast, depth == podcastDepth {
                podcasts.append(OPMLPodcastImport(
                    feedURL: current.feedURL,
                    title: current.title,
                    overcastId: current.overcastId,
                    episodes: current.episodes
                ))
                activePodcast = nil
                podcastDepth = 0
            }
            depth -= 1
        }

        private static func parseDate(_ text: String) -> Date? {
            if let iso = Instant.parse(text) { return iso }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            for format in [
                "EEE, dd MMM yyyy HH:mm:ss Z",
                "EEE, dd MMM yyyy HH:mm:ss zzz",
                "yyyy-MM-dd'T'HH:mm:ssZ",
            ] {
                formatter.dateFormat = format
                if let date = formatter.date(from: text) { return date }
            }
            return nil
        }
    }
}
