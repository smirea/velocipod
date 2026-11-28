import Feedback
import SwiftUI

struct ListenTabView<Artwork: View>: View {
    @Environment(LocalStore.self) private var store
    let session: PlayerSession
    let onOpenPlaylist: (Playlist) -> Void
    let onCreatePlaylist: () -> Void
    let onOpenAudiobook: (Audiobook) -> Void
    let onJumpToTab: (AppTab) -> Void
    @ViewBuilder let artwork: (PlayableItem, CGFloat) -> Artwork

    @Observe(Playlist.all) private var playlists
    @Observe(Audiobook.all) private var audiobooks
    @Observe(Episode.all) private var episodes
    @Observe(Podcast.all) private var podcasts
    @Observe(MediaState.all) private var mediaStates
    @Observe(LocalMedia.all) private var localMedia
    @Observe(AppSettings.current) private var settings

    var body: some View {
        let stateById = Dictionary(uniqueKeysWithValues: mediaStates.map { ($0.id, $0) })
        let localById = Dictionary(uniqueKeysWithValues: localMedia.map { ($0.mediaId, $0) })
        let podcastById = Dictionary(uniqueKeysWithValues: podcasts.map { ($0.id, $0) })
        let bookById = Dictionary(uniqueKeysWithValues: audiobooks.map { ($0.id, $0) })
        let episodeById = Dictionary(uniqueKeysWithValues: episodes.map { ($0.id, $0) })

        let continueItems = buildContinueItems(
            stateById: stateById,
            bookById: bookById,
            episodeById: episodeById,
            podcastById: podcastById
        )
        let queuePlaylist = playlists.first(where: { $0.id == Playlist.queueID })
        let queueItems: [PlayableItem] = (queuePlaylist?.itemIds ?? []).compactMap { id in
            buildPlayable(id: id, bookById: bookById, episodeById: episodeById, podcastById: podcastById, stateById: stateById)
        }
        let recentUnplayedEpisodes: [PlayableItem] = episodes
            .filter { !(stateById[$0.id]?.isFinished ?? false) && !(stateById[$0.id]?.isArchived ?? false) }
            .prefix(8)
            .compactMap { ep in
                buildEpisodePlayable(ep, podcast: podcastById[ep.podcastId], state: stateById[ep.id])
            }

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if !playlists.isEmpty {
                    playlistsStrip(
                        playlists: playlists,
                        stateById: stateById,
                        localById: localById
                    )
                }

                if !continueItems.isEmpty {
                    sectionHeader("Continue Listening", count: continueItems.count)
                    VStack(spacing: 10) {
                        ForEach(continueItems) { item in
                            continueCard(
                                item: item,
                                state: stateById[item.id],
                                local: localById[item.id],
                                book: bookById[item.id]
                            )
                        }
                    }
                    .padding(.horizontal, Theme.margin)
                }

                if !queueItems.isEmpty {
                    HStack {
                        sectionHeader("Up Next", count: queueItems.count)
                        Spacer()
                        Button("Clear") {
                            store.modify(Playlist.self, id: Playlist.queueID) {
                                $0.itemIds = []
                                $0.updatedAt = .now
                            }
                        }
                        .font(AppFont.chip)
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.trailing, Theme.margin)
                    }
                    VStack(spacing: 8) {
                        ForEach(queueItems) { item in
                            queueRow(
                                item: item,
                                state: stateById[item.id],
                                local: localById[item.id]
                            )
                        }
                    }
                    .padding(.horizontal, Theme.margin)
                }

                if !recentUnplayedEpisodes.isEmpty {
                    sectionHeader("Recent Episodes", count: recentUnplayedEpisodes.count)
                    VStack(spacing: 8) {
                        ForEach(recentUnplayedEpisodes) { item in
                            recentEpisodeRow(
                                item: item,
                                state: stateById[item.id],
                                local: localById[item.id]
                            )
                        }
                    }
                    .padding(.horizontal, Theme.margin)
                }

                if continueItems.isEmpty && queueItems.isEmpty && recentUnplayedEpisodes.isEmpty {
                    emptyState
                        .padding(.top, 36)
                        .padding(.horizontal, Theme.margin)
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .screenTitle("Listen")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    onCreatePlaylist()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New Smart Playlist")
            }
        }
        .feedback(self)
    }

    // MARK: - Playlists Strip

    private func playlistsStrip(
        playlists: [Playlist],
        stateById: [String: MediaState],
        localById: [String: LocalMedia]
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    ForEach(playlists) { playlist in
                        let color = Theme.playlistColor(playlist.color)
                        let count = playlistBadgeCount(playlist, stateById: stateById, localById: localById)
                        Button {
                            onOpenPlaylist(playlist)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: playlist.icon)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(color)
                                    .accessibilityHidden(true)
                                Text(playlist.name)
                                    .font(AppFont.chip)
                                    .foregroundStyle(Theme.textPrimary)
                                if count > 0 {
                                    Text("\(count)")
                                        .font(AppFont.badge)
                                        .foregroundStyle(color)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(color.opacity(0.16), in: .capsule)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .glassEffect(.regular.tint(color.opacity(0.14)).interactive(), in: .capsule)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(playlist.name) playlist, \(count) items")
                    }
                }
                .padding(.horizontal, Theme.margin)
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Continue Listening Card

    private func continueCard(
        item: PlayableItem,
        state: MediaState?,
        local: LocalMedia?,
        book: Audiobook?
    ) -> some View {
        let isActive = session.currentItem?.id == item.id
        let isPlaying = isActive && session.snapshot.isPlaying
        let position = isActive ? session.snapshot.currentTimeSeconds : (state?.positionSeconds ?? 0)
        let duration = max(1, item.durationSeconds)
        let progress = min(1, max(0, position / duration))
        let remaining = max(0, duration - position)
        let dlProgress = session.downloads.activeProgress[item.id]

        return HStack(spacing: 12) {
            Button {
                session.play(item: item)
            } label: {
                HStack(spacing: 12) {
                    artwork(item, 60)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(item.mediaKind == .audiobook ? "BOOK" : item.subtitle.uppercased())
                                .font(AppFont.badge)
                                .foregroundStyle(item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent)
                                .lineLimit(1)
                            downloadBadge(local: local, progress: dlProgress)
                        }
                        Text(item.title)
                            .font(AppFont.listTitle)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        ProgressView(value: progress)
                            .tint(item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent)
                        HStack {
                            Text(Formatters.remaining(remaining, rate: item.effectiveConfig.speed))
                                .font(AppFont.rowDetail)
                                .foregroundStyle(Theme.textSecondary)
                            Spacer()
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(AppFont.time)
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(isPlaying ? "Pause" : "Resume") \(item.title), \(Formatters.remaining(remaining, rate: item.effectiveConfig.speed))")

            VStack(spacing: 8) {
                Button {
                    session.play(item: item)
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .bold))
                        .frame(width: 38, height: 38)
                }
                .prominentButton(tint: item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent)
                .buttonBorderShape(.circle)
                .accessibilityLabel(isPlaying ? "Pause \(item.title)" : "Play \(item.title)")

                if let book {
                    Button {
                        onOpenAudiobook(book)
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Details for \(book.title)")
                }
            }
        }
        .padding(12)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cornerRadius))
        .rowSwipeActions(
            leading: [
                SwipeAction(title: "Play Next", systemImage: "text.insert", tint: Theme.accent) {
                    session.addToQueue(item, playNext: true)
                },
            ],
            trailing: trailingActions(for: item, local: local)
        )
        .feedback("ContinueItem", data: item.title)
    }

    // MARK: - Queue & Recent Rows

    private func queueRow(item: PlayableItem, state: MediaState?, local: LocalMedia?) -> some View {
        let isActive = session.currentItem?.id == item.id
        let isPlaying = isActive && session.snapshot.isPlaying
        let remaining = max(0, item.durationSeconds - (state?.positionSeconds ?? 0))
        let dlProgress = session.downloads.activeProgress[item.id]

        return HStack(spacing: 12) {
            Button {
                session.play(item: item)
            } label: {
                HStack(spacing: 12) {
                    artwork(item, 46)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title)
                            .font(AppFont.rowTitle)
                            .foregroundStyle(isActive ? Theme.accent : Theme.textPrimary)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Text(item.subtitle)
                                .font(AppFont.rowDetail)
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                            Text("·").foregroundStyle(Theme.textTertiary)
                            Text(Formatters.remaining(remaining, rate: item.effectiveConfig.speed))
                                .font(AppFont.rowDetail)
                                .foregroundStyle(Theme.textSecondary)
                            downloadBadge(local: local, progress: dlProgress)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: isPlaying ? "waveform" : "play.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(Theme.accent)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play \(item.title)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.smallCornerRadius))
        .rowSwipeActions(
            leading: [
                SwipeAction(title: "Move to Top", systemImage: "arrow.up.to.line", tint: Theme.accent) {
                    session.addToQueue(item, playNext: true)
                },
            ],
            trailing: [
                SwipeAction(title: "Remove from Queue", systemImage: "minus.circle", tint: Theme.warning) {
                    store.modify(Playlist.self, id: Playlist.queueID) {
                        $0.itemIds.removeAll { $0 == item.id }
                        $0.updatedAt = .now
                    }
                },
            ] + trailingActions(for: item, local: local)
        )
        .feedback("QueueItem", data: item.title)
    }

    private func recentEpisodeRow(item: PlayableItem, state: MediaState?, local: LocalMedia?) -> some View {
        let isActive = session.currentItem?.id == item.id
        let remaining = max(0, item.durationSeconds - (state?.positionSeconds ?? 0))
        let dlProgress = session.downloads.activeProgress[item.id]

        return Button {
            session.play(item: item)
        } label: {
            HStack(spacing: 12) {
                artwork(item, 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(AppFont.rowTitle)
                        .foregroundStyle(isActive ? Theme.accent : Theme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        Text(item.subtitle)
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                        if item.durationSeconds > 0 {
                            Text("·").foregroundStyle(Theme.textTertiary)
                            Text(Formatters.remaining(remaining, rate: item.effectiveConfig.speed))
                                .font(AppFont.rowDetail)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        downloadBadge(local: local, progress: dlProgress)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Theme.surface, in: .rect(cornerRadius: Theme.smallCornerRadius))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .rowSwipeActions(
            leading: [
                SwipeAction(title: "Play Next", systemImage: "text.insert", tint: Theme.accent) {
                    session.addToQueue(item, playNext: true)
                },
                SwipeAction(title: "Play Last", systemImage: "text.append", tint: Theme.voiceBoost) {
                    session.addToQueue(item, playNext: false)
                },
            ],
            trailing: trailingActions(for: item, local: local)
        )
        .accessibilityLabel("\(item.title), \(item.subtitle)")
        .feedback("RecentEpisode", data: item.title)
    }

    // MARK: - Helpers

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(AppFont.sectionTitle)
                .foregroundStyle(Theme.textPrimary)
            Text("\(count)")
                .font(AppFont.badge)
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(.horizontal, Theme.margin)
    }

    @ViewBuilder
    private func downloadBadge(local: LocalMedia?, progress: Double?) -> some View {
        if let progress, progress > 0, progress < 1 {
            Text("\(Int((progress * 100).rounded()))%")
                .font(AppFont.badge)
                .foregroundStyle(Theme.voiceBoost)
        } else if local?.state == .downloaded {
            Image(systemName: "arrow.down.circle.fill")
                .font(.caption2)
                .foregroundStyle(Theme.success)
                .accessibilityLabel("Downloaded")
        } else if local?.state == .queued || local?.state == .downloading {
            Image(systemName: "arrow.down.circle")
                .font(.caption2)
                .foregroundStyle(Theme.warning)
                .accessibilityLabel("Downloading")
        }
    }

    private func trailingActions(for item: PlayableItem, local: LocalMedia?) -> [SwipeAction] {
        var actions: [SwipeAction] = [
            SwipeAction(title: "Mark Finished", systemImage: "checkmark.circle", tint: Theme.success) {
                store.updateMediaState(id: item.id, kind: item.mediaKind) {
                    $0.isFinished = true
                    $0.finishedAt = .now
                    $0.positionSeconds = 0
                }
            },
        ]
        if local?.state == .downloaded {
            actions.append(
                SwipeAction.destructive("Remove Download") {
                    session.downloads.removeLocalFile(mediaId: item.id, kind: item.mediaKind)
                }
            )
        }
        return actions
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            ContentUnavailableView(
                "Ready to Listen",
                systemImage: "headphones",
                description: Text("Subscribe to podcasts or start an audiobook from your library.")
            )
            HStack(spacing: 12) {
                Button {
                    onJumpToTab(.audiobooks)
                } label: {
                    Label("Audiobooks", systemImage: "book.closed")
                }
                .primaryPill(tint: Theme.audiobookAccent)

                Button {
                    onJumpToTab(.podcasts)
                } label: {
                    Label("Podcasts", systemImage: "dot.radiowaves.left.and.right")
                }
                .secondaryPill()
            }
        }
    }

    private func playlistBadgeCount(
        _ playlist: Playlist,
        stateById: [String: MediaState],
        localById: [String: LocalMedia]
    ) -> Int {
        if playlist.kind == .queue {
            return playlist.itemIds.count
        }
        let rules = playlist.rules
        let included = Set(rules.includedPodcastIds)
        let excluded = Set(rules.excludedPodcastIds)
        var total = episodes.count { ep in
            if !included.isEmpty && !included.contains(ep.podcastId) { return false }
            if excluded.contains(ep.podcastId) { return false }
            let state = stateById[ep.id]
            if rules.unplayedOnly && (state?.isFinished ?? false) { return false }
            if state?.isArchived == true { return false }
            if rules.downloadedOnly && localById[ep.id]?.state != .downloaded { return false }
            return true
        }
        if rules.includeAudiobooks {
            total += audiobooks.count { book in
                let state = stateById[book.id]
                if rules.unplayedOnly && (state?.isFinished ?? false) { return false }
                if rules.downloadedOnly && localById[book.id]?.state != .downloaded { return false }
                return true
            }
        }
        return total
    }

    private func buildContinueItems(
        stateById: [String: MediaState],
        bookById: [String: Audiobook],
        episodeById: [String: Episode],
        podcastById: [String: Podcast]
    ) -> [PlayableItem] {
        var ids = mediaStates
            .filter { $0.isInProgress && !$0.isArchived }
            .sorted { ($0.lastHeardAt ?? $0.updatedAt) > ($1.lastHeardAt ?? $1.updatedAt) }
            .map(\.id)

        if let currentId = session.currentItem?.id {
            ids.removeAll { $0 == currentId }
            ids.insert(currentId, at: 0)
        }

        return ids.prefix(8).compactMap { id in
            buildPlayable(id: id, bookById: bookById, episodeById: episodeById, podcastById: podcastById, stateById: stateById)
        }
    }

    private func buildPlayable(
        id: String,
        bookById: [String: Audiobook],
        episodeById: [String: Episode],
        podcastById: [String: Podcast],
        stateById: [String: MediaState]
    ) -> PlayableItem? {
        if let book = bookById[id] {
            let state = stateById[book.id]
            return PlayableItem(
                id: book.id,
                mediaKind: .audiobook,
                title: book.title,
                subtitle: book.primarySeries ?? book.primaryAuthor,
                author: book.primaryAuthor,
                podcastId: nil,
                durationSeconds: book.durationSeconds,
                sampleRateHz: book.sampleRateHz,
                integratedLufs: book.integratedLufs,
                chapters: book.chapters,
                skipSegments: [],
                mediaKey: book.audioKey,
                remoteAudioURL: nil,
                coverKey: book.coverKey,
                artworkURL: nil,
                pdfKey: book.pdfKey,
                summary: book.description,
                audioSizeBytes: book.audioSizeBytes,
                initialPositionSeconds: state?.positionSeconds ?? 0,
                effectiveConfig: settings.effectiveConfig(for: book, state: state),
                allowsCellular: settings.allowsCellular(override: state?.overrides.cellularOverride ?? .inherit)
            )
        }
        if let ep = episodeById[id] {
            return buildEpisodePlayable(ep, podcast: podcastById[ep.podcastId], state: stateById[ep.id])
        }
        return nil
    }

    private func buildEpisodePlayable(_ ep: Episode, podcast: Podcast?, state: MediaState?) -> PlayableItem {
        PlayableItem(
            id: ep.id,
            mediaKind: .episode,
            title: ep.title,
            subtitle: podcast?.title ?? "Podcast",
            author: podcast?.author ?? "",
            podcastId: ep.podcastId,
            durationSeconds: ep.durationSeconds,
            sampleRateHz: 44100,
            integratedLufs: nil,
            chapters: [],
            skipSegments: [],
            mediaKey: nil,
            remoteAudioURL: URL(string: ep.audioUrl),
            coverKey: nil,
            artworkURL: (ep.artworkUrl ?? podcast?.artworkUrl).flatMap(URL.init(string:)),
            pdfKey: nil,
            summary: ep.summary,
            audioSizeBytes: ep.audioSizeBytes,
            initialPositionSeconds: state?.positionSeconds ?? 0,
            effectiveConfig: settings.effectiveConfig(for: podcast, state: state),
            allowsCellular: settings.allowsCellular(podcast: podcast, state: state)
        )
    }
}
