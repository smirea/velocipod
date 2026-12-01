import Foundation

struct PodcastSearchResult: Codable, Hashable, Identifiable, Sendable {
    let title: String
    let author: String
    let feedUrl: String
    let artworkUrl: String?
    let genres: [String]

    var id: String { feedUrl }
}

/// A feed read by `GET /api/podcasts/preview` for a show that isn't subscribed yet. Nothing in it is stored.
struct PodcastPreview: Decodable, Sendable {
    struct Episode: Decodable, Hashable, Identifiable, Sendable {
        let guid: String
        let title: String
        let publishedAt: String?
        let durationSeconds: Double

        var id: String { guid }
    }

    let title: String
    let author: String
    let description: String
    let artworkUrl: String?
    let episodes: [Episode]
}

/// A feed item from `GET /api/podcasts/:id/archive`; `isStored` ones are already synced episodes.
struct ArchiveEpisode: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let isStored: Bool
    let guid: String
    let title: String
    let summary: String
    let publishedAt: String?
    let durationSeconds: Double
    let audioUrl: String
    let audioSizeBytes: Int64
    let audioType: String?
    let artworkUrl: String?
    let chaptersUrl: String?
    let transcriptUrl: String?

    func episode(podcastId: String) -> Episode {
        Episode(
            id: id,
            podcastId: podcastId,
            guid: guid,
            title: title,
            summary: summary,
            publishedAt: publishedAt.flatMap(Instant.parse) ?? .distantPast,
            durationSeconds: durationSeconds,
            audioUrl: audioUrl,
            audioSizeBytes: audioSizeBytes,
            artworkUrl: artworkUrl,
            chaptersUrl: chaptersUrl,
            transcriptUrl: transcriptUrl
        )
    }
}

struct PodcastPollResult: Codable, Hashable, Sendable {
    let podcastId: String
    let title: String
    let status: String
    let added: Int
    let error: String?
}

struct PodcastRefreshResult: Codable, Hashable, Sendable {
    let polled: [PodcastPollResult]
    let pending: Int
}

struct OPMLImportSummary: Codable, Hashable, Sendable {
    let podcasts: Int
    let subscribed: Int
    let seededStates: Int
    let seededPlaylists: Int
    let polled: [PodcastPollResult]
    let pending: Int
}

struct PodcastServiceError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Owner-authenticated client for the server's `/api/podcasts` routes. Every write lands in the synced
/// tables server-side, so callers never patch catalog rows locally; sync brings them down.
struct PodcastService: Sendable {
    /// Polls one batch per call; the server caps each call at 8 feeds.
    static let pollBatch = 8

    var baseURL: URL = AppEnvironment.apiURL
    var token: @Sendable () -> String = { AppEnvironment.ownerToken }

    private struct Subscribed: Decodable { let addedEpisodes: Int }
    private struct SearchResponse: Decodable { let results: [PodcastSearchResult] }
    private struct ArchiveResponse: Decodable { let items: [ArchiveEpisode] }
    private struct MaterializeResponse: Decodable { let ids: [String] }
    private struct ErrorBody: Decodable { let error: String? }
    private struct Empty: Decodable {}

    /// `artworkUrl` is the Apple Podcasts artwork, which the server keeps when the feed has no show artwork.
    @discardableResult
    func subscribe(feedUrl: String, artworkUrl: String? = nil) async throws -> Int {
        var body = ["feedUrl": feedUrl]
        body["artworkUrl"] = artworkUrl
        return try await send("POST", "api/podcasts", body: body, as: Subscribed.self).addedEpisodes
    }

    func unsubscribe(podcastId: String, purge: Bool = false) async throws {
        _ = try await send("DELETE", "api/podcasts/\(podcastId)", query: purge ? [URLQueryItem(name: "purge", value: "1")] : [], as: Empty.self)
    }

    @discardableResult
    func refresh(podcastId: String? = nil) async throws -> PodcastRefreshResult {
        let body: [String: String] = podcastId.map { ["podcastId": $0] } ?? [:]
        return try await send("POST", "api/podcasts/refresh", body: body, as: PodcastRefreshResult.self)
    }

    /// Polls batches until every subscribed feed was fetched once (the server picks the stalest each time).
    func refreshAll(subscribedCount: Int) async throws {
        let rounds = max(1, Int((Double(subscribedCount) / Double(Self.pollBatch)).rounded(.up)))
        for _ in 0..<rounds {
            try Task.checkCancellation()
            try await refresh()
        }
    }

    private struct ITunesSearchResponse: Decodable {
        struct Entry: Decodable {
            let collectionName: String?
            let trackName: String?
            let artistName: String?
            let feedUrl: String?
            let artworkUrl600: String?
            let artworkUrl100: String?
            let genres: [String]?
        }
        let results: [Entry]
    }

    func search(_ term: String) async throws -> [PodcastSearchResult] {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        // Query Apple Podcasts directly from the device so shared Cloudflare Worker egress IPs
        // aren't rate-limited with HTTP 429; fall back to the server route if direct search fails.
        do {
            return try await searchAppleDirect(trimmed)
        } catch {
            return try await send(
                "GET",
                "api/podcasts/search",
                query: [URLQueryItem(name: "q", value: trimmed)],
                as: SearchResponse.self
            ).results
        }
    }

    private func searchAppleDirect(_ term: String) async throws -> [PodcastSearchResult] {
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            URLQueryItem(name: "media", value: "podcast"),
            URLQueryItem(name: "entity", value: "podcast"),
            URLQueryItem(name: "limit", value: "20"),
            URLQueryItem(name: "term", value: term),
        ]
        var request = URLRequest(url: components.url!, timeoutInterval: 20)
        request.setValue("Velocipod/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw PodcastServiceError(message: "Apple Podcasts search answered HTTP \(status).")
        }
        let decoded = try JSONDecoder().decode(ITunesSearchResponse.self, from: data)
        return decoded.results.compactMap { entry in
            guard let feedUrl = entry.feedUrl, !feedUrl.isEmpty else { return nil }
            return PodcastSearchResult(
                title: entry.collectionName ?? entry.trackName ?? "",
                author: entry.artistName ?? "",
                feedUrl: feedUrl,
                artworkUrl: entry.artworkUrl600 ?? entry.artworkUrl100,
                genres: (entry.genres ?? []).filter { $0 != "Podcasts" }
            )
        }
    }

    func preview(feedUrl: String) async throws -> PodcastPreview {
        try await send("GET", "api/podcasts/preview", query: [URLQueryItem(name: "feedUrl", value: feedUrl)], as: PodcastPreview.self)
    }

    func archive(podcastId: String) async throws -> [ArchiveEpisode] {
        try await send("GET", "api/podcasts/\(podcastId)/archive", as: ArchiveResponse.self).items
    }

    /// Stores archive items as synced episodes (with a manual `media_state` so pruning keeps them).
    @discardableResult
    func materialize(podcastId: String, items: [ArchiveEpisode]) async throws -> [String] {
        try await send("POST", "api/podcasts/\(podcastId)/archive", body: ["items": items], as: MaterializeResponse.self).ids
    }

    func importOPML(_ xml: String) async throws -> OPMLImportSummary {
        try await send("POST", "api/podcasts/import-opml", body: ["xml": xml], as: OPMLImportSummary.self)
    }

    private func send<Response: Decodable>(
        _ method: String,
        _ path: String,
        query: [URLQueryItem] = [],
        body: (some Encodable)? = nil as String?,
        as _: Response.Type
    ) async throws -> Response {
        var url = baseURL.appending(path: path)
        if !query.isEmpty {
            // URLQueryItem leaves `+` raw, and the server's URLSearchParams reads it as a space.
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            components.queryItems = query
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            url = components.url!
        }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = method
        request.setValue("Bearer \(token())", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
            throw PodcastServiceError(message: message ?? "The server answered HTTP \(status).")
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }
}
