import Feedback
import SwiftUI

/// A search result before subscribing: show info, Subscribe, and the feed's episodes read through the server.
/// Episodes are listed, not playable: playing needs synced episode rows, which only a subscribe creates.
struct PodcastPreviewView: View {
    let result: PodcastSearchResult
    let state: SearchResultRow.SubscribeState
    let onSubscribe: () -> Void

    @State private var preview: PodcastPreview?
    @State private var loadError: String?
    @State private var showsFullDescription = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header
                subscribeButton
                    .padding(.horizontal, Theme.margin)
                    .padding(.vertical, 16)
                episodes
            }
            .padding(.bottom, 32)
        }
        .detailTitle(result.title)
        .task { if preview == nil { await load() } }
        .feedback(self)
    }

    private var title: String {
        preview.map(\.title).flatMap { $0.isEmpty ? nil : $0 } ?? result.title
    }

    private var author: String {
        preview.map(\.author).flatMap { $0.isEmpty ? nil : $0 } ?? result.author
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                PodcastArtwork(url: (result.artworkUrl ?? preview?.artworkUrl).flatMap(URL.init(string:)), size: 112)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(AppFont.sectionTitle)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(3)
                    if !author.isEmpty {
                        Text(author)
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                    }
                    if let genre = result.genres.first {
                        Text(genre)
                            .font(AppFont.chip)
                            .foregroundStyle(Theme.podcastAccent)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            if let description = preview?.description, !description.isEmpty {
                Text(description)
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(showsFullDescription ? nil : 3)
                    .onTapGesture { withAnimation(.snappy) { showsFullDescription.toggle() } }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint(showsFullDescription ? "Collapses the description" : "Shows the full description")
            }
        }
        .padding(.horizontal, Theme.margin)
        .padding(.top, 8)
        .feedback("Header", data: title)
    }

    @ViewBuilder
    private var subscribeButton: some View {
        switch state {
        case .available:
            Button("Subscribe", systemImage: "plus", action: onSubscribe)
                .primaryPill(tint: Theme.podcastAccent)
        case .adding:
            Button {} label: {
                ProgressView().tint(Theme.onAccent)
            }
            .primaryPill(tint: Theme.podcastAccent)
            .disabled(true)
            .accessibilityLabel("Subscribing")
        case .subscribed:
            Button("Subscribed", systemImage: "checkmark") {}
                .secondaryPill()
                .disabled(true)
        }
    }

    @ViewBuilder
    private var episodes: some View {
        if let preview {
            if preview.episodes.isEmpty {
                ContentUnavailableView("No Episodes", systemImage: "tray", description: Text("This feed lists no episodes yet."))
                    .padding(.top, 24)
            } else {
                Text(preview.episodes.count == 1 ? "1 Episode" : "\(preview.episodes.count) Episodes")
                    .font(AppFont.listTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, Theme.margin)
                    .padding(.bottom, 4)
                ForEach(preview.episodes) { episode in
                    PreviewEpisodeRow(episode: episode)
                    Divider().padding(.leading, Theme.margin)
                }
            }
        } else if let loadError {
            ContentUnavailableView {
                Label("Feed Unavailable", systemImage: "exclamationmark.icloud")
            } description: {
                Text(loadError)
            } actions: {
                Button("Try Again") { Task { await load() } }.secondaryPill()
            }
            .padding(.top, 24)
        } else {
            ProgressView("Reading the feed…")
                .frame(maxWidth: .infinity)
                .padding(.top, 32)
        }
    }

    private func load() async {
        loadError = nil
        do {
            preview = try await PodcastService().preview(feedUrl: result.feedUrl)
        } catch is CancellationError {
        } catch {
            loadError = error.localizedDescription
        }
    }
}

private struct PreviewEpisodeRow: View {
    let episode: PodcastPreview.Episode

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(episode.title)
                .font(AppFont.rowTitle)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
            if !metaLine.isEmpty {
                Text(metaLine)
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 10)
        .padding(.horizontal, Theme.margin)
        .accessibilityElement(children: .combine)
        .feedback(self)
    }

    private var metaLine: String {
        var parts: [String] = []
        if let publishedAt = episode.publishedAt.flatMap(Instant.parse) {
            parts.append(publishedAt.formatted(Calendar.current.isDate(publishedAt, equalTo: .now, toGranularity: .year)
                ? .dateTime.month(.abbreviated).day()
                : .dateTime.month(.abbreviated).day().year()))
        }
        if episode.durationSeconds > 0 { parts.append(Formatters.duration(episode.durationSeconds)) }
        return parts.joined(separator: " · ")
    }
}
