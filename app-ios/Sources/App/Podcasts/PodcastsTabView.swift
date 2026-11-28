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
    @State private var refreshError: String?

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

        List {
            Section {
                ForEach(playlists) { playlist in
                    NavigationLink(value: PodcastRoute.playlist(playlist.id)) {
                        PlaylistListRow(playlist: playlist)
                    }
                }
                Button {
                    editor = PlaylistEditorTarget(playlist: nil)
                } label: {
                    Label("New Smart Playlist", systemImage: "plus.circle")
                        .font(AppFont.rowTitle)
                }
            } header: {
                Text("Playlists").font(AppFont.sectionTitle).foregroundStyle(Theme.textPrimary).textCase(nil)
            }

            Section {
                ForEach(podcasts) { podcast in
                    let unplayed = byPodcast[podcast.id] ?? []
                    NavigationLink(value: PodcastRoute.podcast(podcast.id)) {
                        PodcastListRow(podcast: podcast, unplayedCount: unplayed.count, latest: unplayed.map(\.publishedAt).max())
                    }
                }
            } header: {
                if !podcasts.isEmpty {
                    Text("Podcasts").font(AppFont.sectionTitle).foregroundStyle(Theme.textPrimary).textCase(nil)
                }
            }
        }
        .listStyle(.plain)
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
                refreshError = error.localizedDescription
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
        .alert("Refresh Failed", isPresented: Binding(get: { refreshError != nil }, set: { if !$0 { refreshError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(refreshError ?? "")
        }
        .feedback(self)
    }
}

struct PlaylistEditorTarget: Identifiable {
    let playlist: Playlist?
    var id: String { playlist?.id ?? "new" }
}

struct PlaylistListRow: View {
    let playlist: Playlist

    var body: some View {
        let color = Theme.playlistColor(playlist.color)
        HStack(spacing: 12) {
            Image(systemName: playlist.icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.onAccent)
                .frame(width: 32, height: 32)
                .background(color, in: .rect(cornerRadius: Theme.tinyCornerRadius))
                .accessibilityHidden(true)
            Text(playlist.name)
                .font(AppFont.listTitle)
                .foregroundStyle(Theme.textPrimary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .feedback(self)
    }
}

struct PodcastListRow: View {
    let podcast: Podcast
    let unplayedCount: Int
    let latest: Date?

    var body: some View {
        HStack(spacing: 12) {
            PodcastArtwork(url: podcast.artworkUrl.flatMap(URL.init(string:)), size: 56)
            VStack(alignment: .leading, spacing: 3) {
                Text(podcast.title)
                    .font(AppFont.listTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                if let latest {
                    Text(latest.formatted(.relative(presentation: .named)))
                        .font(AppFont.rowDetail)
                        .foregroundStyle(Theme.textSecondary)
                } else if !podcast.author.isEmpty {
                    Text(podcast.author)
                        .font(AppFont.rowDetail)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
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
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(unplayedCount > 0 ? "\(unplayedCount) unplayed" : "No unplayed episodes")
        .feedback(self)
    }
}
