import Feedback
import SwiftUI

/// Playback hooks and live player state the podcast screens hand to every row.
@MainActor
struct PodcastPlaybackActions {
    let downloadCenter: DownloadCenter
    let onPlay: (PlayableItem) -> Void
    let onQueueNext: (PlayableItem) -> Void
    let onDownload: (PlayableItem) -> Void
    let onRemoveDownload: (String) -> Void
    let activeMediaId: String?
    let isPlaying: Bool

    func row(
        item: PlayableItem,
        publishedAt: Date?,
        state: MediaState?,
        local: LocalMedia?,
        showsPodcastTitle: Bool = false,
        surface: Color = Theme.background,
        horizontalPadding: CGFloat = Theme.margin,
        verticalPadding: CGFloat = 10,
        artworkSize: CGFloat = 52,
        artworkCornerRadius: CGFloat = Theme.tinyCornerRadius,
        prepare: (@MainActor () async -> Void)? = nil
    ) -> EpisodeRow {
        let prepared: (@escaping @MainActor () -> Void) -> @MainActor () -> Void = { action in
            guard let prepare else { return action }
            return { Task { @MainActor in await prepare(); action() } }
        }
        return EpisodeRow(
            item: item,
            publishedAt: publishedAt,
            state: state,
            local: local,
            showsPodcastTitle: showsPodcastTitle,
            isActive: activeMediaId == item.id,
            isPlaying: isPlaying && activeMediaId == item.id,
            surface: surface,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            artworkSize: artworkSize,
            artworkCornerRadius: artworkCornerRadius,
            progressSlot: downloadCenter.progressSlot(for: item.id),
            onPlay: {
                onPlay(item)
                if let prepare { Task { @MainActor in await prepare() } }
            },
            onQueueNext: prepared { onQueueNext(item) },
            onDownload: prepared { onDownload(item) },
            onRemoveDownload: { onRemoveDownload(item.id) }
        )
    }
}

enum PodcastRoute: Hashable {
    case podcast(String)
}

/// Subscribed shows with zero separator lines: pinned shows open as cards holding up to three recent
/// unfinished episodes, and unpinned shows list below with unread/read counts for the recent window.
struct PodcastsTabView: View {
    @Environment(LocalStore.self) private var store

    let downloadCenter: DownloadCenter
    let onPlay: (PlayableItem) -> Void
    let onQueueNext: (PlayableItem) -> Void
    let onDownload: (PlayableItem) -> Void
    let onRemoveDownload: (String) -> Void
    let activeMediaId: String?
    let isPlaying: Bool

    @Observe(Podcast.subscribed, async: true) private var podcasts
    @Observe(Episode.summaries, async: true) private var episodes
    @Observe(MediaState.all, async: true) private var states
    @Observe(LocalMedia.all, async: true) private var localMedia
    @Observe(AppSettings.current, async: true) private var settings

    @State private var showingAdd = false
    @State private var unsubscribing: Podcast?
    @State private var error: String?

    private static let artworkSize: CGFloat = 56

    private var actions: PodcastPlaybackActions {
        PodcastPlaybackActions(
            downloadCenter: downloadCenter,
            onPlay: onPlay,
            onQueueNext: onQueueNext,
            onDownload: onDownload,
            onRemoveDownload: onRemoveDownload,
            activeMediaId: activeMediaId,
            isPlaying: isPlaying
        )
    }

    var body: some View {
        let stateById = Dictionary(states.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let localById = Dictionary(localMedia.map { ($0.mediaId, $0) }, uniquingKeysWith: { a, _ in a })
        let episodesByPodcast = Dictionary(grouping: episodes, by: \.podcastId)
        let window = settings.podcasts.recentEpisodeWindow
        let now = Date.now
        let summaries = podcasts.map {
            PodcastsHome.summary(
                for: $0,
                episodes: episodesByPodcast[$0.id] ?? [],
                states: stateById,
                window: window,
                now: now
            )
        }
        let pinned = summaries.filter(\.podcast.isPinned)
        let unpinned = summaries.filter { !$0.podcast.isPinned }

        GeometryReader { geometry in
            let columns = LibraryColumns(geometry)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !pinned.isEmpty {
                        LazyVGrid(columns: columns.rows(inset: Theme.margin, spacing: 14), spacing: 14) {
                            ForEach(pinned) { summary in
                                PinnedPodcastCard(
                                    summary: summary,
                                    actions: actions,
                                    stateById: stateById,
                                    localById: localById,
                                    settings: settings,
                                    onTogglePin: { togglePin(summary.podcast) },
                                    onUnsubscribe: { unsubscribing = summary.podcast }
                                )
                            }
                        }
                        .padding(.horizontal, Theme.margin)
                        .padding(.top, 8)
                        .padding(.bottom, unpinned.isEmpty ? 28 : 20)
                    }

                    if !unpinned.isEmpty {
                        LazyVGrid(columns: columns.rows(), spacing: 2) {
                            ForEach(unpinned) { summary in
                                unpinnedRow(summary)
                            }
                        }
                        .padding(.top, pinned.isEmpty ? 6 : 0)
                        .padding(.bottom, 28)
                    }
                }
                .animation(.snappy, value: podcasts.map { "\($0.id)-\($0.isPinned)" })
            }
        }
        .overlay {
            if podcasts.isEmpty {
                ContentUnavailableView {
                    Label("No Podcasts", systemImage: "dot.radiowaves.left.and.right")
                } description: {
                    Text("Search Apple Podcasts, paste a feed URL, or import your Overcast OPML.")
                } actions: {
                    Button("Add Podcast") { showingAdd = true }.prominentButton()
                }
            }
        }
        .refreshable {
            do {
                try await PodcastService().refreshAll(subscribedCount: podcasts.count)
            } catch {
                self.error = error.localizedDescription
            }
        }
        .tabRoot("Podcasts")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add Podcast", systemImage: "plus") { showingAdd = true }
            }
        }
        .navigationDestination(for: PodcastRoute.self) { route in
            switch route {
            case .podcast(let id): PodcastDetailView(podcastId: id, actions: actions)
            }
        }
        .sheet(isPresented: $showingAdd) {
            AddPodcastSheet()
        }
        .alert(
            "Unsubscribe from \(unsubscribing?.title ?? "")?",
            isPresented: Binding(get: { unsubscribing != nil }, set: { if !$0 { unsubscribing = nil } }),
            presenting: unsubscribing
        ) { podcast in
            Button("Unsubscribe", role: .destructive) { Task { await unsubscribe(podcast) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Something Went Wrong", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .feedback(self)
    }

    private func unpinnedRow(_ summary: PodcastsHome.ShowSummary) -> some View {
        let podcast = summary.podcast
        return NavigationLink(value: PodcastRoute.podcast(podcast.id)) {
            PodcastListRow(
                podcast: podcast,
                downloadCenter: downloadCenter,
                artworkSize: Self.artworkSize,
                recentCount: summary.recentCount,
                hasUnread: summary.hasUnread,
                latest: summary.latestRecentPublishedAt
            )
        }
        .buttonStyle(.plain)
        .background(Theme.background)
        .contextMenu {
            Button("Pin", systemImage: "pin") { togglePin(podcast) }
            Button("Unsubscribe", systemImage: "trash", role: .destructive) { unsubscribing = podcast }
        }
        .rowSwipeActions(
            leading: [SwipeAction(title: "Pin", systemImage: "pin.fill", tint: Theme.accent) {
                togglePin(podcast)
            }],
            trailing: [SwipeAction.destructive("Unsubscribe") { unsubscribing = podcast }]
        )
    }

    private func togglePin(_ podcast: Podcast) {
        store.edit(Podcast.self, id: podcast.id) { $0.isPinned.toggle() }
    }

    private func unsubscribe(_ podcast: Podcast) async {
        do {
            try await PodcastService().unsubscribe(podcastId: podcast.id)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Pinned show card: tappable title header opens the show page, and up to three recent unfinished
/// episodes sit underneath with their own artwork and swipe actions.
private struct PinnedPodcastCard: View {
    let summary: PodcastsHome.ShowSummary
    let actions: PodcastPlaybackActions
    let stateById: [String: MediaState]
    let localById: [String: LocalMedia]
    let settings: AppSettings
    let onTogglePin: () -> Void
    let onUnsubscribe: () -> Void

    private static let cardSurface = Color(.secondarySystemBackground)
    private static let cornerRadius: CGFloat = 20

    var body: some View {
        let podcast = summary.podcast
        VStack(alignment: .leading, spacing: 0) {
            NavigationLink(value: PodcastRoute.podcast(podcast.id)) {
                header(podcast)
            }
            .buttonStyle(.plain)
            .background(Self.cardSurface)
            .contextMenu {
                Button("Unpin", systemImage: "pin.slash", action: onTogglePin)
                Button("Unsubscribe", systemImage: "trash", role: .destructive, action: onUnsubscribe)
            }
            .rowSwipeActions(
                leading: [SwipeAction(title: "Unpin", systemImage: "pin.slash.fill", tint: Theme.accent, action: onTogglePin)],
                trailing: [SwipeAction.destructive("Unsubscribe", action: onUnsubscribe)]
            )

            if !summary.previewEpisodes.isEmpty {
                VStack(spacing: 0) {
                    ForEach(summary.previewEpisodes) { episode in
                        let state = stateById[episode.id]
                        let local = localById[episode.id]
                        let item = PlayableItem.make(
                            episode: episode,
                            podcast: podcast,
                            state: state,
                            local: local,
                            settings: settings
                        )
                        actions.row(
                            item: item,
                            publishedAt: episode.publishedAt,
                            state: state,
                            local: local,
                            surface: Self.cardSurface,
                            horizontalPadding: 14,
                            verticalPadding: 8,
                            artworkSize: 54,
                            artworkCornerRadius: Theme.smallCornerRadius
                        )
                    }
                }
                .padding(.bottom, 6)
            }
        }
        .background(Self.cardSurface)
        .clipShape(.rect(cornerRadius: Self.cornerRadius, style: .continuous))
        .feedback(self)
    }

    @ViewBuilder
    private func header(_ podcast: Podcast) -> some View {
        if summary.previewEpisodes.isEmpty {
            HStack(spacing: 12) {
                CoverArtworkView(
                    podcastArtworkUrl: podcast.artworkUrl,
                    downloadCenter: actions.downloadCenter,
                    cornerRadius: Theme.smallCornerRadius
                )
                .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 2) {
                    Text(podcast.title)
                        .font(AppFont.listTitle)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Theme.podcastAccent)
                            .accessibilityHidden(true)
                        Text("No new episodes")
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(.rect)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Pinned, \(podcast.title), no new episodes")
            .accessibilityHint("Opens podcast page")
            .feedback("PinnedHeader", data: podcast.title)
        } else {
            HStack(spacing: 8) {
                Image(systemName: "pin.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.podcastAccent)
                    .accessibilityHidden(true)
                Text(podcast.title)
                    .font(AppFont.sectionTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if summary.recentCount > 0 {
                    PodcastCountBadge(count: summary.recentCount, hasUnread: summary.hasUnread)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .contentShape(.rect)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(headerAccessibilityLabel(for: podcast))
            .accessibilityHint("Opens podcast page")
            .feedback("PinnedHeader", data: podcast.title)
        }
    }

    private func headerAccessibilityLabel(for podcast: Podcast) -> String {
        if summary.recentCount == 0 { return "Pinned, \(podcast.title), no new episodes" }
        let countText = summary.hasUnread ? "\(summary.recentCount) new" : "\(summary.recentCount) recent unplayed"
        return "Pinned, \(podcast.title), \(countText)"
    }
}

/// Recent unfinished count: filled accent pill when unread (new episodes since the show was last opened),
/// plain secondary numeral with no background once read.
struct PodcastCountBadge: View {
    let count: Int
    let hasUnread: Bool

    var body: some View {
        Text("\(count)")
            .font(.system(.caption, design: .rounded, weight: hasUnread ? .bold : .semibold))
            .monospacedDigit()
            .foregroundStyle(hasUnread ? Theme.onAccent : Theme.textSecondary)
            .padding(.horizontal, hasUnread ? 7 : 4)
            .padding(.vertical, hasUnread ? 3 : 2)
            .frame(minWidth: 24)
            .background {
                if hasUnread {
                    Capsule().fill(Theme.podcastAccent)
                }
            }
            .accessibilityLabel(hasUnread ? "\(count) new" : "\(count) recent unplayed")
            .feedback("CountBadge", data: (count: count, unread: hasUnread))
    }
}

struct PodcastListRow: View {
    let podcast: Podcast
    let downloadCenter: DownloadCenter
    let artworkSize: CGFloat
    let recentCount: Int
    let hasUnread: Bool
    let latest: Date?

    var body: some View {
        HStack(spacing: 14) {
            CoverArtworkView(
                podcastArtworkUrl: podcast.artworkUrl,
                downloadCenter: downloadCenter,
                cornerRadius: Theme.smallCornerRadius
            )
            .frame(width: artworkSize, height: artworkSize)

            VStack(alignment: .leading, spacing: 3) {
                Text(podcast.title)
                    .font(AppFont.listTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                if let latest {
                    Text(latest.formatted(.relative(presentation: .named)))
                        .font(AppFont.rowDetail)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                } else if !podcast.author.isEmpty {
                    Text(podcast.author)
                        .font(AppFont.rowDetail)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if recentCount > 0 {
                PodcastCountBadge(count: recentCount, hasUnread: hasUnread)
            }
        }
        .padding(.horizontal, Theme.margin)
        .padding(.vertical, 9)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityValue(recentCount == 0 ? "No recent unplayed episodes" : "")
        .feedback(self)
    }
}
