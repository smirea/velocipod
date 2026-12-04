import Feedback
import SwiftUI

/// Listen leads with what to resume: the newest book and the newest episode in progress as two big cards, then new
/// episodes from followed shows, then Previously (the reverse queue of everything else started and unfinished).
struct ListenTabView<Artwork: View>: View {
    @Environment(LocalStore.self) private var store
    @Environment(\.openMedia) private var openMedia
    let session: PlayerSession
    let downloadCenter: DownloadCenter
    let onOpenPlaylist: (Playlist) -> Void
    let onJumpToTab: (AppTab) -> Void
    @ViewBuilder let artwork: (PlayableItem, CGFloat) -> Artwork

    @Observe(Playlist.builtIn, async: true) private var playlists
    @Observe(Audiobook.summaries, async: true) private var audiobooks
    @Observe(Episode.summaries, async: true) private var episodes
    @Observe(Podcast.all, async: true) private var podcasts
    @Observe(MediaState.all, async: true) private var mediaStates
    @Observe(LocalMedia.all, async: true) private var localMedia
    @Observe(AppSettings.current, async: true) private var settings

    @State private var cardRowWidth: CGFloat = 0

    private static var rowArtworkSize: CGFloat { 64 }

    var body: some View {
        let stateById = Dictionary(mediaStates.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let localById = Dictionary(localMedia.map { ($0.mediaId, $0) }, uniquingKeysWith: { a, _ in a })
        let podcastById = Dictionary(podcasts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let bookById = Dictionary(audiobooks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let episodeById = Dictionary(episodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let make: (MediaRef) -> PlayableItem? = { ref in
            if let book = bookById[ref.id] {
                return .make(audiobook: book, state: stateById[ref.id], local: localById[ref.id], settings: settings)
            }
            guard let episode = episodeById[ref.id] else { return nil }
            return .make(
                episode: episode,
                podcast: podcastById[episode.podcastId],
                state: stateById[ref.id],
                local: localById[ref.id],
                settings: settings
            )
        }

        let loaded = (session.currentItem ?? session.pendingPlayItem).map { MediaRef(id: $0.id, kind: $0.mediaKind) }
        let resume = ListenHome.resume(ListenHome.unfinished(states: mediaStates, loaded: loaded))
        let book = resume.book.flatMap(make)
        let episode = resume.episode.flatMap(make)
        let previously = resume.previously.compactMap(make)
        let fresh = ListenHome.newEpisodes(
            episodes: episodes,
            podcasts: podcasts,
            states: stateById,
            excluding: Set([resume.book?.id, resume.episode?.id].compactMap(\.self)),
            now: .now
        )
        .map { PlayableItem.make(episode: $0, podcast: podcastById[$0.podcastId], state: stateById[$0.id], local: localById[$0.id], settings: settings) }
        let publishedAt = Dictionary(episodes.map { ($0.id, $0.publishedAt) }, uniquingKeysWith: { a, _ in a })
        let isEmpty = book == nil && episode == nil && fresh.isEmpty && previously.isEmpty && session.finishedPrompt == nil

        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if !playlists.isEmpty {
                    playlistsStrip(playlists: playlists, stateById: stateById, localById: localById)
                }

                if let prompt = session.finishedPrompt {
                    FinishedCard(prompt: prompt, session: session)
                        .padding(.horizontal, Theme.margin)
                }

                if book != nil || episode != nil {
                    resumeCards(book: book, episode: episode, stateById: stateById, localById: localById)
                }

                if !fresh.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        sectionHeader("New Episodes")
                        rows(fresh) { item in
                            newEpisodeRow(item: item, publishedAt: publishedAt[item.id], local: localById[item.id])
                        }
                    }
                }

                if !previously.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        sectionHeader("Previously")
                        rows(previously) { item in
                            previouslyRow(item: item, state: stateById[item.id], local: localById[item.id])
                        }
                    }
                }

                if isEmpty {
                    emptyState
                        .padding(.top, 36)
                        .padding(.horizontal, Theme.margin)
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .tabRoot("Listen", hidesNavigationBar: true)
        .feedback(self)
    }

    // MARK: - Resume Cards

    private func resumeCards(
        book: PlayableItem?,
        episode: PlayableItem?,
        stateById: [String: MediaState],
        localById: [String: LocalMedia]
    ) -> some View {
        let size = max(120, (cardRowWidth - 14) / 2)
        return HStack(alignment: .top, spacing: 14) {
            if let book {
                resumeCard(item: book, size: size, state: stateById[book.id], local: localById[book.id])
            } else {
                emptyCard(size: size, symbol: "book.closed.fill", title: "No book in progress", tint: Theme.audiobookAccent, tab: .audiobooks)
            }
            if let episode {
                resumeCard(item: episode, size: size, state: stateById[episode.id], local: localById[episode.id])
            } else {
                emptyCard(size: size, symbol: "dot.radiowaves.left.and.right", title: "No episode in progress", tint: Theme.podcastAccent, tab: .podcasts)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { cardRowWidth = $0 }
        .padding(.horizontal, Theme.margin)
    }

    private func resumeCard(item: PlayableItem, size: CGFloat, state: MediaState?, local: LocalMedia?) -> some View {
        let isActive = session.activeMediaId == item.id
        let isPlaying = isActive && session.isPlaying
        let canPlay = downloadCenter.canPlay(local)
        let tint = item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent
        let storedPosition = state?.positionSeconds ?? 0
        let duration = max(1, item.durationSeconds)

        return Button {
            session.play(item: item)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                artwork(item, size)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 48, height: 48)
                            .glassEffect(.regular.tint(tint.opacity(0.85)), in: .circle)
                            .padding(10)
                    }
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(item.mediaKind == .audiobook ? "BOOK" : item.subtitle.uppercased())
                            .font(AppFont.badge)
                            .foregroundStyle(tint)
                            .lineLimit(1)
                        ListenDownloadBadge(local: local, progressSlot: downloadCenter.progressSlot(for: item.id))
                    }
                    Text(item.title)
                        .font(.system(.title3, design: .rounded, weight: .bold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                    LiveProgress(
                        session: session,
                        isActive: session.currentItem?.id == item.id,
                        storedPosition: storedPosition,
                        duration: duration,
                        speed: item.effectiveConfig.speed,
                        tint: tint
                    )
                }
            }
            .frame(width: size, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!canPlay)
        .unavailable(!canPlay)
        .contextMenu {
            Button("Show Details", systemImage: item.mediaKind == .audiobook ? "book" : "info.circle") { openMedia(item) }
            Button(item.mediaKind == .audiobook ? "Mark Finished" : "Mark Played", systemImage: "checkmark.circle") {
                session.setPlayed(true, id: item.id, kind: item.mediaKind)
            }
            if !isActive {
                Button("Remove from Listen", systemImage: "minus.circle") { remove(item) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(isPlaying ? "Pause" : "Resume") \(item.title), \(item.mediaKind == .audiobook ? "book" : item.subtitle)")
        .accessibilityAction(named: "Show Details") { openMedia(item) }
        .feedback("ResumeCard", data: item.title)
    }

    private func emptyCard(size: CGFloat, symbol: String, title: String, tint: Color, tab: AppTab) -> some View {
        Button {
            onJumpToTab(tab)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                RoundedRectangle(cornerRadius: Theme.smallCornerRadius)
                    .fill(tint.opacity(0.1))
                    .frame(width: size, height: size)
                    .overlay {
                        Image(systemName: symbol)
                            .font(.system(size: 40, weight: .semibold))
                            .foregroundStyle(tint.opacity(0.6))
                            .accessibilityHidden(true)
                    }
                Text(title)
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
            }
            .frame(width: size, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint(tab == .audiobooks ? "Opens Audiobooks" : "Opens Podcasts")
        .feedback("EmptyResumeCard", data: title)
    }

    // MARK: - Rows

    private func rows<Row: View>(_ items: [PlayableItem], @ViewBuilder row: @escaping (PlayableItem) -> Row) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                row(item)
                if index < items.count - 1 {
                    Divider().padding(.leading, Theme.margin + Self.rowArtworkSize + 14)
                }
            }
        }
    }

    private func newEpisodeRow(item: PlayableItem, publishedAt: Date?, local: LocalMedia?) -> some View {
        mediaRow(item: item, local: local) {
            HStack(spacing: 6) {
                if let publishedAt {
                    Text(publishedAt, format: .relative(presentation: .named))
                }
                if item.durationSeconds > 0 {
                    Text("·").foregroundStyle(Theme.textTertiary).accessibilityHidden(true)
                    Text(Formatters.duration(item.durationSeconds))
                }
                ListenDownloadBadge(local: local, progressSlot: downloadCenter.progressSlot(for: item.id))
            }
            .font(AppFont.rowDetail)
            .foregroundStyle(Theme.textSecondary)
        }
        .rowSwipeActions(
            leading: [
                SwipeAction(title: "Play Next", systemImage: "text.insert", tint: Theme.accent) {
                    session.addToQueue(item, playNext: true)
                },
                SwipeAction(title: "Play Last", systemImage: "text.append", tint: Theme.voiceBoost) {
                    session.addToQueue(item, playNext: false)
                },
            ],
            trailing: [
                SwipeAction(title: "Mark Played", systemImage: "checkmark.circle", tint: Theme.success) {
                    session.setPlayed(true, id: item.id, kind: item.mediaKind)
                },
            ]
        )
        .feedback("NewEpisode", data: item.title)
    }

    private func previouslyRow(item: PlayableItem, state: MediaState?, local: LocalMedia?) -> some View {
        let position = state?.positionSeconds ?? 0
        let duration = max(1, item.durationSeconds)
        let tint = item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent
        return mediaRow(item: item, local: local) {
            VStack(alignment: .leading, spacing: 5) {
                ProgressCapsule(progress: position / duration, tint: tint)
                    .frame(maxWidth: 160)
                HStack(spacing: 6) {
                    Text(Formatters.remaining(max(0, duration - position), rate: item.effectiveConfig.speed))
                    ListenDownloadBadge(local: local, progressSlot: downloadCenter.progressSlot(for: item.id))
                }
                .font(AppFont.rowDetail)
                .foregroundStyle(Theme.textSecondary)
            }
        }
        .rowSwipeActions(
            leading: [
                SwipeAction(title: "Play Next", systemImage: "text.insert", tint: Theme.accent) {
                    session.addToQueue(item, playNext: true)
                },
            ],
            trailing: [
                SwipeAction(title: "Remove from Previously", systemImage: "minus.circle", tint: Theme.warning) {
                    remove(item)
                },
                SwipeAction(title: item.mediaKind == .audiobook ? "Mark Finished" : "Mark Played", systemImage: "checkmark.circle", tint: Theme.success) {
                    session.setPlayed(true, id: item.id, kind: item.mediaKind)
                },
            ]
        )
        .feedback("PreviouslyItem", data: item.title)
    }

    /// The artwork plays; the rest of the row opens details.
    private func mediaRow<Detail: View>(
        item: PlayableItem,
        local: LocalMedia?,
        @ViewBuilder detail: () -> Detail
    ) -> some View {
        let isActive = session.activeMediaId == item.id
        let isPlaying = isActive && session.isPlaying
        let canPlay = downloadCenter.canPlay(local)

        return HStack(spacing: 14) {
            Button {
                session.play(item: item)
            } label: {
                artwork(item, Self.rowArtworkSize)
                    .overlay(alignment: .bottomTrailing) { PlayBadge(isPlaying: isPlaying) }
            }
            .buttonStyle(.plain)
            .disabled(!canPlay)
            .accessibilityHidden(true)

            Button {
                openMedia(item)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.mediaKind == .audiobook ? "BOOK" : item.subtitle.uppercased())
                        .font(AppFont.badge)
                        .foregroundStyle(item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent)
                        .lineLimit(1)
                    Text(item.title)
                        .font(AppFont.listTitle)
                        .foregroundStyle(isActive ? Theme.accent : Theme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    detail()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .unavailable(!canPlay)
        .padding(.horizontal, Theme.margin)
        .padding(.vertical, 12)
        .background(Theme.background)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(item.title), \(item.subtitle)")
        .accessibilityHint(item.mediaKind == .audiobook ? "Opens book details" : "Opens episode details")
        .accessibilityAction { openMedia(item) }
        .accessibilityAction(named: isPlaying ? "Pause" : "Play") { if canPlay { session.play(item: item) } }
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

    // MARK: - Helpers

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(.title2, design: .rounded, weight: .bold))
            .foregroundStyle(Theme.textPrimary)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, Theme.margin)
    }

    /// Removing archives the item; hearing it again brings it back.
    private func remove(_ item: PlayableItem) {
        store.updateMediaState(id: item.id, kind: item.mediaKind) { $0.isArchived = true }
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
        SmartPlaylistResolver.resolve(
            playlist: playlist,
            podcasts: podcasts,
            episodes: episodes,
            audiobooks: audiobooks,
            states: stateById,
            localMedia: localById,
            settings: settings
        ).count
    }
}

/// Shown when an item ends and nothing continues it: the show's next episode, or Back to the reverse queue's top.
private struct FinishedCard: View {
    let prompt: FinishedPrompt
    let session: PlayerSession

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Label("Finished", systemImage: "checkmark.circle.fill")
                    .font(AppFont.chip)
                    .foregroundStyle(Theme.success)
                Spacer()
                Button {
                    session.dismissFinishedPrompt()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 28, height: 28)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
            Text(prompt.finished.title)
                .font(AppFont.listTitle)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
            HStack(spacing: 10) {
                if let next = prompt.next {
                    choice("Next Episode", systemImage: "forward.end.fill", item: next)
                        .prominentButton(tint: Theme.podcastAccent)
                }
                if let back = prompt.back {
                    choice("Back to", systemImage: "arrow.uturn.backward", item: back)
                        .buttonStyle(.glass)
                        .foregroundStyle(Theme.textPrimary)
                }
            }
            .buttonBorderShape(.roundedRectangle(radius: 14))
            .controlSize(.large)
        }
        .padding(16)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: Theme.cornerRadius))
        .feedback(self)
    }

    private func choice(_ title: String, systemImage: String, item: PlayableItem) -> some View {
        Button {
            session.play(item: item)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Label(title, systemImage: systemImage)
                    .font(AppFont.chip)
                Text(item.title)
                    .font(AppFont.rowTitle)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityLabel("\(title) \(item.title)")
    }
}

private struct ListenDownloadBadge: View {
    let local: LocalMedia?
    let progressSlot: DownloadProgressSlot

    var body: some View {
        if let progress = progressSlot.fraction, progress > 0, progress < 1 {
            Text("\(Int((progress * 100).rounded()))%")
                .font(AppFont.badge)
                .foregroundStyle(Theme.voiceBoost)
        } else if local?.state == .queued || local?.state == .downloading {
            Image(systemName: "arrow.down.circle")
                .font(.caption2)
                .foregroundStyle(Theme.warning)
                .accessibilityLabel("Downloading")
        }
    }
}

private struct LiveProgress: View {
    let session: PlayerSession
    let isActive: Bool
    let storedPosition: Double
    let duration: Double
    let speed: Double
    let tint: Color

    var body: some View {
        let position = isActive ? session.snapshot.currentTimeSeconds : storedPosition
        // The loaded item's duration is the decoded file's, which can be shorter than the catalog's.
        let duration = isActive && session.snapshot.durationSeconds > 0 ? session.snapshot.durationSeconds : duration
        let progress = min(1, max(0, position / duration))
        VStack(alignment: .leading, spacing: 5) {
            ProgressCapsule(progress: progress, tint: tint)
            Text(Formatters.remaining(max(0, duration - position), rate: speed))
                .font(AppFont.rowDetail)
                .foregroundStyle(Theme.textSecondary)
        }
    }
}
