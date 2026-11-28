import Feedback
import SwiftUI

/// A resolved playlist: Play All, swipeable rows, and drag-to-reorder for the Queue.
struct PlaylistDetailView: View {
    @Environment(LocalStore.self) private var store
    @Environment(DownloadCenter.self) private var downloadCenter

    let playlistId: String
    let actions: PodcastPlaybackActions

    @Observe(Playlist.all, async: true) private var playlists
    @Observe(Podcast.all, async: true) private var podcasts
    @Observe(Episode.summaries, async: true) private var episodes
    @Observe(Audiobook.summaries, async: true) private var audiobooks
    @Observe(MediaState.all, async: true) private var states
    @Observe(LocalMedia.all, async: true) private var localMedia
    @Observe(AppSettings.current, async: true) private var settings

    @State private var editing: PlaylistEditorTarget?
    @State private var editMode: EditMode = .inactive

    var body: some View {
        let playlist = playlists.first { $0.id == playlistId }
        let stateById = Dictionary(states.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let localById = Dictionary(localMedia.map { ($0.mediaId, $0) }, uniquingKeysWith: { a, _ in a })
        let dates = Dictionary(episodes.map { ($0.id, $0.publishedAt) }, uniquingKeysWith: { a, _ in a })
        let items = playlist.map {
            SmartPlaylistResolver.resolve(
                playlist: $0,
                podcasts: podcasts,
                episodes: episodes,
                audiobooks: audiobooks,
                states: stateById,
                localMedia: localById,
                settings: settings
            )
        } ?? []
        let isQueue = playlist?.kind == .queue

        List {
            if let playlist {
                header(playlist, items: items, playable: items.filter { downloadCenter.canPlay(localById[$0.id]) })
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
            }
            ForEach(items) { item in
                actions.row(
                    item: item,
                    publishedAt: dates[item.id],
                    state: stateById[item.id],
                    local: localById[item.id],
                    showsPodcastTitle: true
                )
                .listRowInsets(EdgeInsets())
                .listRowSeparatorTint(Theme.separator)
            }
            .onMove(perform: isQueue ? { source, destination in move(source, to: destination, visible: items) } : nil)
        }
        .listStyle(.plain)
        .environment(\.editMode, $editMode)
        .overlay {
            if playlist != nil, items.isEmpty {
                ContentUnavailableView(
                    isQueue ? "Queue Is Empty" : "Nothing to Play",
                    systemImage: playlist?.icon ?? "list.bullet",
                    description: Text(isQueue ? "Swipe right on an episode and choose Play Next." : "No episodes match this playlist's rules yet.")
                )
            }
        }
        .detailTitle(playlist?.name ?? "Playlist", subtitle: items.isEmpty ? nil : "\(items.count) items")
        .toolbar {
            if isQueue, items.count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(editMode.isEditing ? "Done" : "Reorder", systemImage: editMode.isEditing ? "checkmark" : "arrow.up.arrow.down") {
                        withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                    }
                }
            }
            if let playlist {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit Playlist", systemImage: "slider.horizontal.3") { editing = PlaylistEditorTarget(playlist: playlist) }
                }
            }
        }
        .sheet(item: $editing) { target in
            SmartPlaylistEditorSheet(playlist: target.playlist)
        }
        .feedback(self)
    }

    /// Offline, Play All starts with what's downloaded and queues only that, skipping what can't play.
    private func header(_ playlist: Playlist, items: [PlayableItem], playable: [PlayableItem]) -> some View {
        let color = Theme.playlistColor(playlist.color)
        let remaining = items.reduce(0.0) { total, item in
            let position = states.first { $0.id == item.id }?.positionSeconds ?? 0
            return total + max(0, item.durationSeconds - position) / max(0.5, item.effectiveConfig.speed)
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: playlist.icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.onAccent)
                    .frame(width: 40, height: 40)
                    .background(color, in: .rect(cornerRadius: Theme.smallCornerRadius))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.kind == .queue ? "Up Next" : playlist.sortOrder.label)
                        .font(AppFont.chip)
                        .foregroundStyle(Theme.textSecondary)
                    if remaining > 0 {
                        Text("\(Formatters.duration(remaining)) at your speeds")
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if !items.isEmpty {
                Button("Play All", systemImage: "play.fill") { playAll(playable, from: playlist) }
                    .primaryPill(tint: color)
                    .disabled(playable.isEmpty)
            }
        }
        .padding(.horizontal, Theme.margin)
        .padding(.vertical, 12)
        .feedback("Header", data: playlist.name)
    }

    /// Plays the first item and puts the rest at the front of the Queue so playback continues in order.
    private func playAll(_ items: [PlayableItem], from playlist: Playlist) {
        guard let first = items.first else { return }
        let rest = items.dropFirst().map(\.id)
        if playlist.kind != .queue {
            store.modify(Playlist.self, id: Playlist.queueID) { queue in
                let restSet = Set(rest)
                queue.itemIds = rest + queue.itemIds.filter { !restSet.contains($0) && $0 != first.id }
                queue.updatedAt = .now
            }
        }
        actions.onPlay(first)
    }

    /// Reorders the visible rows and maps the move back onto the Queue's stored `itemIds` (which may also
    /// hold played or missing items the list hides).
    private func move(_ source: IndexSet, to destination: Int, visible: [PlayableItem]) {
        var ids = visible.map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        let reordered = ids
        let shown = Set(reordered)
        store.modify(Playlist.self, id: playlistId) { playlist in
            var next = reordered.makeIterator()
            playlist.itemIds = playlist.itemIds.map { shown.contains($0) ? next.next() ?? $0 : $0 }
            playlist.updatedAt = .now
        }
    }
}
