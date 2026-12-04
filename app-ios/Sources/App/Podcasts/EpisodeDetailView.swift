import Feedback
import SwiftUI

/// Overcast-style episode page: artwork, show and title, progress, play / download / queue actions,
/// then show notes and chapters. Chapters come from the downloaded file, else the feed's chapters JSON,
/// else timestamps listed in the show notes.
struct EpisodeDetailView: View {
    let episodeId: String
    let session: PlayerSession

    @Environment(LocalStore.self) private var store
    @Environment(DownloadCenter.self) private var downloadCenter
    @Observe private var entry: EpisodeEntry?
    @Observe(AppSettings.current) private var settings

    @State private var pane: Pane = .notes
    @State private var fallbackChapters: [MediaChapter] = []
    @State private var pendingJump: PendingPositionJump?

    enum Pane: String, CaseIterable, Identifiable {
        case notes = "Show Notes"
        case chapters = "Chapters"
        var id: String { rawValue }
    }

    init(episodeId: String, session: PlayerSession) {
        self.episodeId = episodeId
        self.session = session
        _entry = Observe(EpisodeEntry.byId(episodeId))
    }

    var body: some View {
        Group {
            if let entry {
                content(entry)
            } else {
                ProgressView("Loading episode…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: entry?.episode) { await loadFallbackChapters() }
        .positionJumpAlert($pendingJump, session: session)
        .feedback(self)
    }

    private func resolvedChapters(_ entry: EpisodeEntry) -> [MediaChapter] {
        let local = entry.local?.localChapters ?? []
        return local.isEmpty ? fallbackChapters : local
    }

    private func content(_ entry: EpisodeEntry) -> some View {
        let item = entry.playableItem(settings: settings)
        let chapters = resolvedChapters(entry)
        let canPlay = downloadCenter.canPlay(entry.local)
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                hero(entry, item: item)
                actions(entry, item: item, canPlay: canPlay)
                if chapters.isEmpty {
                    notes(entry)
                } else {
                    Picker("Section", selection: $pane) {
                        ForEach(Pane.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    switch pane {
                    case .notes: notes(entry)
                    case .chapters: chapterList(entry, item: item, chapters: chapters, canPlay: canPlay)
                    }
                }
            }
            .padding(.horizontal, Theme.margin)
            .padding(.bottom, 32)
        }
        .detailTitle(entry.podcast?.title ?? "Episode")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis") {
                    Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                        session.addToQueue(item, playNext: true)
                    }
                    Button("Play Last", systemImage: "text.append") {
                        session.addToQueue(item, playNext: false)
                    }
                    Button(entry.isFinished ? "Mark Unplayed" : "Mark Played", systemImage: entry.isFinished ? "circle" : "checkmark.circle") {
                        session.setPlayed(!entry.isFinished, id: entry.id, kind: .episode)
                    }
                    Button(entry.isArchived ? "Unarchive" : "Archive", systemImage: entry.isArchived ? "tray.and.arrow.up" : "archivebox") {
                        session.setArchived(!entry.isArchived, id: entry.id, kind: .episode)
                    }
                }
            }
        }
    }

    // MARK: Hero

    private func hero(_ entry: EpisodeEntry, item: PlayableItem) -> some View {
        VStack(spacing: 14) {
            CoverArtworkView(
                key: item.artworkURL?.absoluteString,
                downloadCenter: downloadCenter,
                cornerRadius: Theme.cornerRadius,
                placeholderSymbol: "dot.radiowaves.left.and.right",
                tint: Theme.podcastAccent,
                targetPixels: 660
            )
            .frame(maxWidth: 220)
            .shadow(color: .black.opacity(0.25), radius: 18, y: 10)
            .padding(.top, 8)
            VStack(spacing: 6) {
                Text(entry.podcast?.title ?? "Podcast")
                    .font(AppFont.chip)
                    .foregroundStyle(Theme.podcastAccent)
                Text(entry.episode.title)
                    .font(.system(.title2, design: .rounded, weight: .bold))
                    .multilineTextAlignment(.center)
                Text(metaLine(entry))
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity)
        .feedback("Hero", data: entry.episode.title)
    }

    private func metaLine(_ entry: EpisodeEntry) -> String {
        var parts: [String] = []
        if entry.episode.publishedAt > .distantPast {
            parts.append(entry.episode.publishedAt.formatted(date: .abbreviated, time: .omitted))
        }
        if entry.durationSeconds > 0 {
            parts.append(Formatters.duration(entry.durationSeconds))
        }
        if entry.episode.audioSizeBytes > 0 {
            parts.append(Formatters.bytes(entry.episode.audioSizeBytes))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Actions

    private func actions(_ entry: EpisodeEntry, item: PlayableItem, canPlay: Bool) -> some View {
        let isActive = session.activeMediaId == entry.id
        let isPlaying = isActive && session.isPlaying
        let progress = downloadCenter.progressSlot(for: entry.id).fraction
        let speed = item.effectiveConfig.speed
        return VStack(spacing: 12) {
            Button {
                session.play(item: item)
            } label: {
                Label(playTitle(entry, isActive: isActive, isPlaying: isPlaying), systemImage: isPlaying ? "pause.fill" : "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .primaryPill(tint: Theme.podcastAccent)
            .disabled(!canPlay)

            if !canPlay {
                Label("You're offline and this episode isn't downloaded.", systemImage: "wifi.slash")
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.textSecondary)
            } else if entry.isInProgress, entry.durationSeconds > 0 {
                VStack(spacing: 4) {
                    ProgressCapsule(progress: entry.positionSeconds / entry.durationSeconds, tint: Theme.podcastAccent)
                    HStack {
                        Text("\(Formatters.clock(entry.positionSeconds)) of \(Formatters.clock(entry.durationSeconds))")
                        Spacer()
                        Text(Formatters.remaining(entry.durationSeconds - entry.positionSeconds, rate: speed))
                    }
                    .font(AppFont.time)
                    .foregroundStyle(Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
            } else if entry.isArchived {
                Label(
                    entry.positionSeconds > 5 ? "Archived at \(Formatters.clock(entry.positionSeconds))" : "Archived",
                    systemImage: "archivebox"
                )
                .font(AppFont.rowDetail)
                .foregroundStyle(Theme.textSecondary)
            }

            HStack(spacing: 10) {
                if let progress {
                    Button {
                        downloadCenter.cancelDownload(mediaId: entry.id)
                    } label: {
                        Label("\(Int(progress * 100))%", systemImage: "xmark.circle")
                            .contentTransition(.numericText())
                    }
                    .secondaryPill()
                    .accessibilityLabel("Cancel download, \(Int(progress * 100)) percent")
                } else if entry.isDownloaded {
                    Button("Remove", systemImage: "trash") {
                        downloadCenter.removeLocalFile(mediaId: entry.id, kind: .episode)
                    }
                    .secondaryPill()
                    .accessibilityLabel("Remove download")
                } else {
                    Button("Download", systemImage: "arrow.down.circle") {
                        downloadCenter.download(item: item, manual: true, allowCellularOverride: item.allowsCellular)
                    }
                    .secondaryPill()
                }
                Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                    session.addToQueue(item, playNext: true)
                }
                .secondaryPill()
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)

            if let local = entry.local, local.state == .failed, let message = local.errorMessage {
                Label("Download failed: \(message)", systemImage: "exclamationmark.triangle.fill")
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.destructive)
            }
        }
        .feedback("Actions", data: (downloaded: entry.isDownloaded, canPlay: canPlay, progress: progress))
    }

    private func playTitle(_ entry: EpisodeEntry, isActive: Bool, isPlaying: Bool) -> String {
        if isActive { return isPlaying ? "Pause" : "Resume" }
        if entry.isFinished { return "Play Again" }
        if entry.isInProgress || (entry.isArchived && entry.positionSeconds > 5) { return "Resume" }
        return "Play"
    }

    // MARK: Notes & chapters

    @ViewBuilder
    private func notes(_ entry: EpisodeEntry) -> some View {
        let text = Formatters.showNotes(entry.episode.summary)
        if text.isEmpty {
            ContentUnavailableView("No Show Notes", systemImage: "text.alignleft", description: Text("This episode has no description."))
        } else {
            Text(text)
                .font(.subheadline)
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .feedback("ShowNotes", data: text.count)
        }
    }

    private func chapterList(_ entry: EpisodeEntry, item: PlayableItem, chapters: [MediaChapter], canPlay: Bool) -> some View {
        let isActive = session.activeMediaId == entry.id
        let current = entry.isInProgress || isActive
            ? chapters.lastIndex(where: { entry.positionSeconds >= $0.startSeconds - 0.1 })
            : nil
        return LazyVStack(spacing: 0) {
            ForEach(Array(chapters.enumerated()), id: \.element.id) { index, chapter in
                ChapterRow(
                    chapter: chapter,
                    isCurrent: index == current,
                    isPast: current.map { index < $0 } ?? entry.isFinished,
                    speed: item.effectiveConfig.speed,
                    tint: Theme.podcastAccent
                ) {
                    let currentPosition = session.currentItem?.id == entry.id
                        ? session.snapshot.currentTimeSeconds
                        : entry.positionSeconds
                    if PlaybackPlaceGuard.requiresConfirmation(
                        currentPositionSeconds: currentPosition,
                        targetSeconds: chapter.startSeconds,
                        isFinished: entry.isFinished,
                        isArchived: entry.isArchived
                    ) {
                        let currentChapter = chapters.last { currentPosition >= $0.startSeconds - 0.1 }?.title
                        pendingJump = PendingPositionJump(
                            mediaId: entry.id,
                            mediaKind: .episode,
                            currentPositionSeconds: currentPosition,
                            currentChapterTitle: currentChapter,
                            targetSeconds: chapter.startSeconds,
                            targetLabel: chapter.title
                        ) {
                            session.play(item: item, startAt: chapter.startSeconds)
                        }
                    } else {
                        session.play(item: item, startAt: chapter.startSeconds)
                    }
                }
                .disabled(!canPlay)
                Divider()
            }
        }
        .unavailable(!canPlay)
    }

    private func loadFallbackChapters() async {
        guard let entry, entry.local?.localChapters.isEmpty ?? true else { return }
        let episode = entry.episode
        if let url = episode.chaptersUrl.flatMap(URL.init(string:)),
           let response = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 15)) {
            let parsed = ChapterParser.parsePodcastChaptersJSON(response.0, totalDurationSeconds: episode.durationSeconds)
            if !parsed.isEmpty {
                fallbackChapters = parsed
                return
            }
        }
        fallbackChapters = ChapterParser.parseShowNotesTimestamps(
            Formatters.showNotes(episode.summary),
            totalDurationSeconds: episode.durationSeconds
        )
    }
}
