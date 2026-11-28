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
    case playlist(String)
}

/// Overcast-style Podcasts home: playlists first, then every subscribed show with its unplayed count.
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
    @Observe(Playlist.all, async: true) private var playlists

    @State private var showingAdd = false
    @State private var editor: PlaylistEditorTarget?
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
        let finished = Set(states.filter { $0.isFinished || $0.isArchived }.map(\.id))
        let byPodcast = Dictionary(grouping: episodes.filter { !finished.contains($0.id) }, by: \.podcastId)

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                sectionHeader("Playlists")
                ForEach(playlists) { playlist in
                    NavigationLink(value: PodcastRoute.playlist(playlist.id)) {
                        PlaylistListRow(playlist: playlist)
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    editor = PlaylistEditorTarget(playlist: nil)
                } label: {
                    Label {
                        Text("New Smart Playlist").font(AppFont.listTitle)
                    } icon: {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 20, weight: .medium))
                            .frame(width: PlaylistListRow.iconSize)
                    }
                    .labelStyle(PlaylistRowLabelStyle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)

                if !podcasts.isEmpty {
                    sectionHeader("Podcasts").padding(.top, 20)
                    ForEach(podcasts) { podcast in
                        let unplayed = byPodcast[podcast.id] ?? []
                        podcastRow(podcast, unplayed: unplayed)
                        if podcast.id != podcasts.last?.id {
                            Divider().padding(.leading, Theme.margin + Self.artworkSize + 12)
                        }
                    }
                }
            }
            .animation(.snappy, value: podcasts.map(\.id))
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
                .padding(.top, 120)
            }
        }
        .refreshable {
            do {
                try await PodcastService().refreshAll(subscribedCount: podcasts.count)
            } catch {
                self.error = error.localizedDescription
            }
        }
        .screenTitle("Podcasts")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add Podcast", systemImage: "plus") { showingAdd = true }
            }
        }
        .navigationDestination(for: PodcastRoute.self) { route in
            switch route {
            case .podcast(let id): PodcastDetailView(podcastId: id, actions: actions)
            case .playlist(let id): PlaylistDetailView(playlistId: id, actions: actions)
            }
        }
        .sheet(isPresented: $showingAdd) {
            AddPodcastSheet()
        }
        .sheet(item: $editor) { target in
            SmartPlaylistEditorSheet(playlist: target.playlist)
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

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(AppFont.sectionTitle)
            .foregroundStyle(Theme.textPrimary)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, Theme.margin)
            .padding(.top, 8)
            .padding(.bottom, 4)
    }

    private func podcastRow(_ podcast: Podcast, unplayed: [Episode]) -> some View {
        NavigationLink(value: PodcastRoute.podcast(podcast.id)) {
            PodcastListRow(
                podcast: podcast,
                artworkSize: Self.artworkSize,
                unplayedCount: unplayed.count,
                latest: unplayed.map(\.publishedAt).max()
            )
        }
        .buttonStyle(.plain)
        .background(Theme.background)
        .rowSwipeActions(
            leading: [SwipeAction(
                title: podcast.isPinned ? "Unpin" : "Pin",
                systemImage: podcast.isPinned ? "pin.slash.fill" : "pin.fill",
                tint: Theme.accent
            ) {
                store.edit(Podcast.self, id: podcast.id) { $0.isPinned.toggle() }
            }],
            trailing: [SwipeAction.destructive("Unsubscribe") { unsubscribing = podcast }],
            fullSwipe: true
        )
    }

    private func unsubscribe(_ podcast: Podcast) async {
        do {
            try await PodcastService().unsubscribe(podcastId: podcast.id)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct PlaylistEditorTarget: Identifiable {
    let playlist: Playlist?
    var id: String { playlist?.id ?? "new" }
}

/// Icon column, then title, with the row's margins: shared by playlist rows and "New Smart Playlist".
private struct PlaylistRowLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.icon
            configuration.title
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.margin)
        .padding(.vertical, 6)
        .contentShape(.rect)
    }
}

struct PlaylistListRow: View {
    static let iconSize: CGFloat = 32

    let playlist: Playlist

    var body: some View {
        Label {
            Text(playlist.name)
                .font(AppFont.listTitle)
                .foregroundStyle(Theme.textPrimary)
        } icon: {
            Image(systemName: playlist.icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.onAccent)
                .frame(width: Self.iconSize, height: Self.iconSize)
                .background(Theme.playlistColor(playlist.color), in: .rect(cornerRadius: Theme.tinyCornerRadius))
                .accessibilityHidden(true)
        }
        .labelStyle(PlaylistRowLabelStyle())
        .accessibilityElement(children: .combine)
        .feedback(self)
    }
}

struct PodcastListRow: View {
    let podcast: Podcast
    let artworkSize: CGFloat
    let unplayedCount: Int
    let latest: Date?

    var body: some View {
        HStack(spacing: 12) {
            PodcastArtwork(url: podcast.artworkUrl.flatMap(URL.init(string:)), size: artworkSize)
            VStack(alignment: .leading, spacing: 3) {
                Text(podcast.title)
                    .font(AppFont.listTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    if podcast.isPinned {
                        Image(systemName: "pin.fill")
                            .font(AppFont.badge)
                            .foregroundStyle(Theme.podcastAccent)
                            .accessibilityLabel("Pinned")
                    }
                    if let latest {
                        Text(latest.formatted(.relative(presentation: .named)))
                    } else if !podcast.author.isEmpty {
                        Text(podcast.author).lineLimit(1)
                    }
                }
                .font(AppFont.rowDetail)
                .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 8)
            if unplayedCount > 0 {
                Text("\(unplayedCount)")
                    .font(AppFont.badge)
                    .foregroundStyle(Theme.podcastAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Theme.podcastAccent.opacity(0.15), in: .capsule)
            }
        }
        .padding(.horizontal, Theme.margin)
        .padding(.vertical, 8)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityValue(unplayedCount > 0 ? "\(unplayedCount) unplayed" : "No unplayed episodes")
        .feedback(self)
    }
}
