import Feedback
import SwiftUI

enum EpisodeFilter: String, CaseIterable, Identifiable {
    case unplayed = "Unplayed"
    case all = "All"
    case archive = "Archive"

    var id: String { rawValue }
}

private struct ViewedMarkKey: Hashable {
    let podcastId: String?
    let lastViewedAt: Date?
    let latestPublishedAt: Date?
}

/// One show: header, Unplayed / All / Archive switcher, and its episodes split at the configured recent window.
/// Opening the screen records `podcasts.last_viewed_at` so the Podcasts tab's badge drops its unread highlight.
struct PodcastDetailView: View {
    let podcastId: String
    let actions: PodcastPlaybackActions

    @Environment(LocalStore.self) private var store
    @Observe private var podcast: Podcast?
    @Observe private var episodes: [Episode]
    @Observe(MediaState.all, async: true) private var states
    @Observe(LocalMedia.all, async: true) private var localMedia
    @Observe(AppSettings.current, async: true) private var settings

    @State private var filter: EpisodeFilter = .unplayed
    @State private var archive: [ArchiveEpisode]?
    @State private var archiveError: String?
    @State private var showingSettings = false
    @State private var showsFullDescription = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openMedia) private var openMedia

    init(podcastId: String, actions: PodcastPlaybackActions) {
        self.podcastId = podcastId
        self.actions = actions
        _podcast = Observe(Podcast.byId(podcastId))
        _episodes = Observe(Episode.forPodcast(podcastId))
    }

    var body: some View {
        let stateById = Dictionary(states.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let localById = Dictionary(localMedia.map { ($0.mediaId, $0) }, uniquingKeysWith: { a, _ in a })
        let window = settings.podcasts.recentEpisodeWindow
        let sortOrder = podcast?.overrides.sortOrder ?? .newestFirst
        let now = Date.now
        let unplayedParts = PodcastsHome.partition(
            episodes.filter { !isPlayed($0.id, stateById) },
            publishedAt: \.publishedAt,
            id: \.id,
            window: window,
            sortOrder: sortOrder,
            now: now
        )
        let viewedKey = ViewedMarkKey(
            podcastId: podcast?.id,
            lastViewedAt: podcast?.lastViewedAt,
            latestPublishedAt: episodes.map(\.publishedAt).max()
        )

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let podcast {
                    header(podcast, recentUnplayed: unplayedParts.recent.count, olderUnplayed: unplayedParts.older.count)
                }
                Picker("Episodes", selection: $filter) {
                    ForEach(EpisodeFilter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, Theme.margin)
                .padding(.vertical, 12)

                switch filter {
                case .unplayed:
                    storedEpisodes(parts: unplayedParts, window: window, stateById: stateById, localById: localById)
                case .all:
                    let allParts = PodcastsHome.partition(
                        episodes,
                        publishedAt: \.publishedAt,
                        id: \.id,
                        window: window,
                        sortOrder: sortOrder,
                        now: now
                    )
                    storedEpisodes(parts: allParts, window: window, stateById: stateById, localById: localById)
                case .archive:
                    archiveEpisodes(window: window, sortOrder: sortOrder, now: now, stateById: stateById, localById: localById)
                }
            }
            .padding(.bottom, 32)
        }
        .refreshable {
            _ = try? await PodcastService().refresh(podcastId: podcastId)
            if filter == .archive { await loadArchive() }
        }
        .detailTitle(podcast?.title ?? "Podcast")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Podcast Settings", systemImage: "slider.horizontal.3") { showingSettings = true }
                    .disabled(podcast == nil)
            }
        }
        .sheet(isPresented: $showingSettings) {
            if let podcast {
                PodcastSettingsSheet(podcast: podcast, settings: settings, onUnsubscribed: { dismiss() })
            }
        }
        .task(id: filter) {
            if filter == .archive, archive == nil { await loadArchive() }
        }
        .task(id: viewedKey) {
            markViewedIfNeeded()
        }
        .feedback(self)
    }

    private func isPlayed(_ id: String, _ states: [String: MediaState]) -> Bool {
        !PodcastsHome.isUnfinished(id, states: states)
    }

    private func markViewedIfNeeded() {
        guard let podcast else { return }
        guard let target = PodcastsHome.viewedTimestamp(for: podcast, episodes: episodes, now: .now) else { return }
        store.edit(Podcast.self, id: podcast.id) { $0.lastViewedAt = target }
    }

    @ViewBuilder
    private func storedEpisodes(
        parts: PodcastsHome.Partition<Episode>,
        window: RecentEpisodeWindow,
        stateById: [String: MediaState],
        localById: [String: LocalMedia]
    ) -> some View {
        if parts.recent.isEmpty && parts.older.isEmpty {
            ContentUnavailableView(
                filter == .unplayed ? "All Caught Up" : "No Episodes",
                systemImage: filter == .unplayed ? "checkmark.circle" : "tray",
                description: Text(filter == .unplayed ? "Every episode of this show is played." : "Pull to refresh the feed.")
            )
            .padding(.top, 40)
        } else {
            ForEach(parts.recent) { episode in
                episodeRow(
                    episode,
                    stateById: stateById,
                    localById: localById,
                    showDivider: episode.id != parts.recent.last?.id
                )
            }
            if !parts.older.isEmpty {
                OlderEpisodesSeparator(label: window.olderLabel)
                ForEach(parts.older) { episode in
                    episodeRow(
                        episode,
                        stateById: stateById,
                        localById: localById,
                        showDivider: episode.id != parts.older.last?.id
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func archiveEpisodes(
        window: RecentEpisodeWindow,
        sortOrder: PodcastSortOrder,
        now: Date,
        stateById: [String: MediaState],
        localById: [String: LocalMedia]
    ) -> some View {
        if let archive {
            let storedById = Dictionary(episodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let parts = PodcastsHome.partition(
                archive,
                publishedAt: { $0.publishedAt.flatMap(Instant.parse) },
                id: \.id,
                window: window,
                sortOrder: sortOrder,
                now: now
            )
            ForEach(parts.recent) { entry in
                archiveRow(entry, storedById: storedById, stateById: stateById, localById: localById, showDivider: entry.id != parts.recent.last?.id)
            }
            if !parts.older.isEmpty {
                OlderEpisodesSeparator(label: window.olderLabel)
                ForEach(parts.older) { entry in
                    archiveRow(entry, storedById: storedById, stateById: stateById, localById: localById, showDivider: entry.id != parts.older.last?.id)
                }
            }
        } else if let archiveError {
            ContentUnavailableView {
                Label("Archive Unavailable", systemImage: "exclamationmark.icloud")
            } description: {
                Text(archiveError)
            } actions: {
                Button("Try Again") { Task { await loadArchive() } }.secondaryPill()
            }
            .padding(.top, 40)
        } else {
            ProgressView("Reading the full feed…")
                .frame(maxWidth: .infinity)
                .padding(.top, 48)
        }
    }

    @ViewBuilder
    private func archiveRow(
        _ entry: ArchiveEpisode,
        storedById: [String: Episode],
        stateById: [String: MediaState],
        localById: [String: LocalMedia],
        showDivider: Bool
    ) -> some View {
        if let stored = storedById[entry.id] {
            episodeRow(stored, stateById: stateById, localById: localById, showDivider: showDivider)
        } else {
            episodeRow(entry.episode(podcastId: podcastId), stateById: stateById, localById: localById, showDivider: showDivider) {
                await materialize(entry)
            }
        }
    }

    private func episodeRow(
        _ episode: Episode,
        stateById: [String: MediaState],
        localById: [String: LocalMedia],
        showDivider: Bool = true,
        prepare: (@MainActor () async -> Void)? = nil
    ) -> some View {
        let state = stateById[episode.id]
        let local = localById[episode.id]
        let item = PlayableItem.make(episode: episode, podcast: podcast, state: state, local: local, settings: settings)
        return VStack(spacing: 0) {
            actions.row(item: item, publishedAt: episode.publishedAt, state: state, local: local, prepare: prepare)
                .environment(\.openMedia, prepare.map { prepare in
                    OpenMediaAction(tab: openMedia.tab) { item in
                        openMedia(item)
                        Task { await prepare() }
                    }
                } ?? openMedia)
            if showDivider {
                Divider().padding(.leading, Theme.margin + 64)
            }
        }
    }

    private func header(_ podcast: Podcast, recentUnplayed: Int, olderUnplayed: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                CoverArtworkView(
                    podcastArtworkUrl: podcast.artworkUrl,
                    downloadCenter: actions.downloadCenter,
                    cornerRadius: Theme.smallCornerRadius,
                    targetPixels: 336
                )
                .frame(width: 112, height: 112)

                VStack(alignment: .leading, spacing: 6) {
                    Text(podcast.title)
                        .font(AppFont.sectionTitle)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(3)
                    if !podcast.author.isEmpty {
                        Text(podcast.author)
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                    }
                    Text(unplayedSummary(recent: recentUnplayed, older: olderUnplayed))
                        .font(AppFont.chip)
                        .foregroundStyle(recentUnplayed > 0 ? Theme.podcastAccent : Theme.textSecondary)
                }
            }
            .accessibilityElement(children: .combine)
            if !podcast.description.isEmpty {
                Text(podcast.description)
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
        .feedback("Header", data: podcast.title)
    }

    private func unplayedSummary(recent: Int, older: Int) -> String {
        switch (recent, older) {
        case (0, 0): "All played"
        case (let r, 0): "\(r) unplayed"
        case (0, let o): "No recent · \(o) older"
        case (let r, let o): "\(r) recent · \(o) older"
        }
    }

    private func loadArchive() async {
        archiveError = nil
        do {
            archive = try await PodcastService().archive(podcastId: podcastId)
        } catch {
            archiveError = error.localizedDescription
        }
    }

    private func materialize(_ entry: ArchiveEpisode) async {
        do {
            try await PodcastService().materialize(podcastId: podcastId, items: [entry])
        } catch {
            archiveError = error.localizedDescription
        }
    }
}

private struct OlderEpisodesSeparator: View {
    let label: String

    var body: some View {
        HStack(spacing: 12) {
            rule
            Text(label)
                .font(AppFont.chip)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize()
            rule
        }
        .padding(.horizontal, Theme.margin)
        .padding(.top, 20)
        .padding(.bottom, 10)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .feedback("OlderEpisodesSeparator", data: label)
    }

    private var rule: some View {
        Rectangle()
            .fill(Theme.textTertiary.opacity(0.45))
            .frame(height: 1)
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
    }
}
