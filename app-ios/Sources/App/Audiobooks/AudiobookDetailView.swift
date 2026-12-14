import Feedback
import SwiftUI

struct AudiobookDetailView: View {
    let bookId: String
    let downloadCenter: DownloadCenter
    let activeMediaId: String?
    let isPlaying: Bool
    let onPlay: (PlayableItem) -> Void
    let onQueueNext: (PlayableItem) -> Void
    var onPlayFrom: ((PlayableItem, Double) -> Void)?

    @Environment(LocalStore.self) private var store
    @Environment(PlayerSession.self) private var session
    @Observe private var entry: AudiobookEntry?
    @Observe private var bookmarks: [Bookmark]
    @Observe(AppSettings.current) private var settings

    @State private var pane: Pane = .chapters
    @State private var showsSettings = false
    @State private var descriptionExpanded = false
    @State private var pdf: PDFDocumentRef?
    @State private var loadingPDF = false
    @State private var errorMessage: String?
    @State private var confirmsOffload = false
    @State private var pendingJump: PendingPositionJump?

    enum Pane: String, CaseIterable, Identifiable {
        case chapters = "Chapters"
        case bookmarks = "Bookmarks"
        var id: String { rawValue }
    }

    init(
        bookId: String,
        downloadCenter: DownloadCenter,
        activeMediaId: String?,
        isPlaying: Bool,
        onPlay: @escaping (PlayableItem) -> Void,
        onQueueNext: @escaping (PlayableItem) -> Void,
        onPlayFrom: ((PlayableItem, Double) -> Void)? = nil
    ) {
        self.bookId = bookId
        self.downloadCenter = downloadCenter
        self.activeMediaId = activeMediaId
        self.isPlaying = isPlaying
        self.onPlay = onPlay
        self.onQueueNext = onQueueNext
        self.onPlayFrom = onPlayFrom
        _entry = Observe(AudiobookEntry.byId(bookId))
        _bookmarks = Observe(Bookmark.forMedia(bookId))
    }

    var body: some View {
        Group {
            if let entry {
                content(entry)
            } else {
                ContentUnavailableView("Book Not Found", systemImage: "book.closed", description: Text("It may have been removed from the library."))
            }
        }
        .sheet(isPresented: $showsSettings) {
            AudiobookSettingsSheet(bookId: bookId, downloadCenter: downloadCenter)
        }
        .sheet(item: $pdf) { ref in
            PDFViewerSheet(url: ref.url, title: entry?.book.title ?? "Companion PDF")
        }
        .alert("Something went wrong", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .alert("Remove Download?", isPresented: $confirmsOffload) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                downloadCenter.removeLocalFile(mediaId: bookId, kind: .audiobook)
            }
        } message: {
            Text("Your progress stays synced. You can download the book again anytime.")
        }
        .positionJumpAlert($pendingJump, session: session)
        .feedback(self)
    }

    private func content(_ entry: AudiobookEntry) -> some View {
        let book = entry.book
        let isActive = activeMediaId == book.id
        return MediaSections { size in
            hero(entry, size: size)
            actions(entry, isActive: isActive)
        } secondary: {
            if !book.description.isEmpty { descriptionSection(book.description) }
            details(book)
            Picker("Section", selection: $pane) {
                ForEach(Pane.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            switch pane {
            case .chapters: chapters(entry, isActive: isActive)
            case .bookmarks: bookmarkList(entry)
            }
        }
        .detailTitle(book.title, subtitle: book.primaryAuthor)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Book Settings", systemImage: "slider.horizontal.3") { showsSettings = true }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis") {
                    Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                        onQueueNext(entry.playableItem(settings: settings))
                    }
                    Button(entry.isFinished ? "Mark Unfinished" : "Mark Finished", systemImage: entry.isFinished ? "arrow.uturn.backward" : "checkmark.circle") {
                        session.setPlayed(!entry.isFinished, id: book.id, kind: .audiobook)
                    }
                    Button(entry.isArchived ? "Unarchive" : "Archive", systemImage: entry.isArchived ? "tray.and.arrow.up" : "archivebox") {
                        session.setArchived(!entry.isArchived, id: book.id, kind: .audiobook)
                    }
                }
            }
        }
    }

    // MARK: Hero

    private func hero(_ entry: AudiobookEntry, size: CGSize) -> some View {
        let book = entry.book
        let horizontal = size.height < 450 && size.width >= 480
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 18)) : AnyLayout(VStackLayout(spacing: 14))
        let cover = horizontal ? 132 : min(260, max(100, size.height - 340))
        return layout {
            CoverArtworkView(audiobook: book, downloadCenter: downloadCenter, cornerRadius: Theme.cornerRadius, targetPixels: 600)
                .frame(maxWidth: cover)
                .feedback("Artwork", data: entry.id)
                .shadow(color: .black.opacity(0.25), radius: 18, y: 10)
                .padding(.top, 8)
            VStack(spacing: 14) {
                VStack(spacing: 4) {
                    Text(book.title)
                        .font(.system(.title2, design: .rounded, weight: .bold))
                        .multilineTextAlignment(.center)
                    if !book.subtitle.isEmpty {
                        Text(book.subtitle)
                            .font(.subheadline)
                            .foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                    Text(book.authors.joined(separator: ", "))
                        .font(AppFont.listTitle)
                        .foregroundStyle(Theme.audiobookAccent)
                        .padding(.top, 2)
                    if !book.narrators.isEmpty {
                        Text("Narrated by \(book.narrators.joined(separator: ", "))")
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
                HStack(spacing: 10) {
                    if let series = book.primarySeries { SeriesBadge(series: series) }
                    Label(Formatters.duration(book.durationSeconds), systemImage: "clock")
                        .font(AppFont.rowDetail)
                        .foregroundStyle(Theme.textSecondary)
                    RatingStars(rating: entry.state?.rating) { AudiobookActions.setRating($0, id: book.id, store: store) }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .feedback("Hero", data: (title: book.title, rating: entry.state?.rating))
    }

    // MARK: Actions

    private func actions(_ entry: AudiobookEntry, isActive: Bool) -> some View {
        let progress = downloadCenter.progressSlot(for: entry.id).fraction
        let canPlay = downloadCenter.canPlay(entry.local)
        return VStack(spacing: 12) {
            Button {
                onPlay(entry.playableItem(settings: settings))
            } label: {
                Label(playTitle(entry, isActive: isActive), systemImage: isActive && isPlaying ? "pause.fill" : "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .primaryPill(tint: Theme.audiobookAccent)
            .disabled(!canPlay)

            if !canPlay {
                Label("You're offline and this book isn't downloaded.", systemImage: "wifi.slash")
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.textSecondary)
            } else if entry.isInProgress {
                VStack(spacing: 4) {
                    ProgressCapsule(progress: entry.progress, tint: Theme.audiobookAccent)
                    HStack {
                        Text("\(Formatters.clock(entry.positionSeconds)) of \(Formatters.clock(entry.book.durationSeconds))")
                        Spacer()
                        Text(entry.remainingLabel(settings: settings))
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
                    Button("Remove", systemImage: "trash") { confirmsOffload = true }
                        .secondaryPill()
                        .accessibilityLabel("Remove download")
                } else {
                    Button("Download", systemImage: "arrow.down.circle") {
                        downloadCenter.download(item: entry.playableItem(settings: settings), manual: true, allowCellularOverride: false)
                    }
                    .secondaryPill()
                }
                Button(entry.isPinned ? "Pinned" : "Pin", systemImage: entry.isPinned ? "pin.fill" : "pin") {
                    downloadCenter.setPinned(!entry.isPinned, mediaId: entry.id, kind: .audiobook)
                }
                .secondaryPill()
                .accessibilityLabel(entry.isPinned ? "Unpin, currently kept offline" : "Keep offline")
                if let pdfKey = entry.book.pdfKey {
                    Button {
                        openPDF(bookId: entry.id, pdfKey: pdfKey)
                    } label: {
                        if loadingPDF {
                            ProgressView().frame(maxWidth: .infinity)
                        } else {
                            Label("PDF", systemImage: "doc.richtext")
                        }
                    }
                    .secondaryPill()
                    .disabled(loadingPDF)
                    .accessibilityLabel("Companion PDF")
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            if let local = entry.local, local.state == .failed, let message = local.errorMessage {
                Label("Download failed: \(message)", systemImage: "exclamationmark.triangle.fill")
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.destructive)
            } else if progress != nil, !downloadCenter.onWiFi, !entry.playableItem(settings: settings).allowsCellular {
                Label("Waiting for Wi-Fi", systemImage: "wifi")
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .feedback("Actions", data: (downloaded: entry.isDownloaded, pinned: entry.isPinned, progress: progress))
    }

    private func playTitle(_ entry: AudiobookEntry, isActive: Bool) -> String {
        if isActive { return isPlaying ? "Pause" : "Resume" }
        if entry.isFinished { return "Listen Again" }
        if entry.isInProgress || (entry.isArchived && entry.positionSeconds > 5) { return "Resume" }
        return "Play"
    }

    private func openPDF(bookId: String, pdfKey: String) {
        loadingPDF = true
        Task {
            defer { loadingPDF = false }
            do {
                pdf = PDFDocumentRef(url: try await downloadCenter.downloadCompanionPDF(bookId: bookId, pdfKey: pdfKey))
            } catch {
                errorMessage = "Could not open the companion PDF. \(error.localizedDescription)"
            }
        }
    }

    // MARK: Description & details

    private func descriptionSection(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(.subheadline)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(descriptionExpanded ? nil : 4)
            Button(descriptionExpanded ? "Less" : "More") {
                withAnimation(.snappy) { descriptionExpanded.toggle() }
            }
            .font(AppFont.chip)
            .foregroundStyle(Theme.audiobookAccent)
        }
        .feedback("Description", data: descriptionExpanded)
    }

    private func details(_ book: Audiobook) -> some View {
        let rows: [(String, String)] = [
            ("Publisher", book.publisher),
            ("Released", book.publishedYear),
            ("Genres", book.genres.prefix(4).joined(separator: ", ")),
            ("Loudness", book.integratedLufs.map { String(format: "%.1f LUFS", $0) } ?? ""),
            ("Size", book.audioSizeBytes > 0 ? Formatters.bytes(book.audioSizeBytes) : ""),
        ].filter { !$0.1.isEmpty }
        return VStack(spacing: 0) {
            ForEach(rows, id: \.0) { row in
                HStack(alignment: .firstTextBaseline) {
                    Text(row.0).foregroundStyle(Theme.textSecondary)
                    Spacer(minLength: 16)
                    Text(row.1).multilineTextAlignment(.trailing)
                }
                .font(AppFont.rowDetail)
                .padding(.vertical, 8)
                .accessibilityElement(children: .combine)
                if row.0 != rows.last?.0 { Divider() }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.smallCornerRadius))
        .feedback("Details", data: book.id)
    }

    // MARK: Chapters & bookmarks

    private func play(_ entry: AudiobookEntry, from seconds: Double, label: String?) {
        let perform = {
            let item = entry.playableItem(settings: settings, startAt: seconds)
            if let onPlayFrom { onPlayFrom(item, seconds) } else { onPlay(item) }
        }
        let currentPosition = session.currentItem?.id == entry.id
            ? session.snapshot.currentTimeSeconds
            : entry.positionSeconds
        if PlaybackPlaceGuard.requiresConfirmation(
            currentPositionSeconds: currentPosition,
            targetSeconds: seconds,
            isFinished: entry.isFinished,
            isArchived: entry.isArchived
        ) {
            let currentChapter = entry.chapterIndex(at: currentPosition).map { entry.book.chapters[$0].title }
            pendingJump = PendingPositionJump(
                mediaId: entry.id,
                mediaKind: .audiobook,
                currentPositionSeconds: currentPosition,
                currentChapterTitle: currentChapter,
                targetSeconds: seconds,
                targetLabel: label,
                perform: perform
            )
            return
        }
        perform()
    }

    @ViewBuilder
    private func chapters(_ entry: AudiobookEntry, isActive: Bool) -> some View {
        if entry.book.chapters.isEmpty {
            ContentUnavailableView("No Chapters", systemImage: "list.bullet", description: Text("This book has no chapter markers."))
        } else {
            let current = entry.isInProgress || isActive ? entry.chapterIndex(at: entry.positionSeconds) : nil
            let canPlay = downloadCenter.canPlay(entry.local)
            LazyVStack(spacing: 0) {
                ForEach(Array(entry.book.chapters.enumerated()), id: \.element.id) { index, chapter in
                    ChapterRow(
                        chapter: chapter,
                        isCurrent: index == current,
                        isPast: current.map { index < $0 } ?? entry.isFinished,
                        speed: entry.speed(settings: settings)
                    ) {
                        play(entry, from: chapter.startSeconds, label: chapter.title)
                    }
                    .disabled(!canPlay)
                    Divider()
                }
            }
            .unavailable(!canPlay)
        }
    }

    @ViewBuilder
    private func bookmarkList(_ entry: AudiobookEntry) -> some View {
        if bookmarks.isEmpty {
            ContentUnavailableView("No Bookmarks", systemImage: "bookmark", description: Text("Add bookmarks from the Now Playing screen."))
        } else {
            let canPlay = downloadCenter.canPlay(entry.local)
            LazyVStack(spacing: 0) {
                ForEach(bookmarks) { bookmark in
                    let bookmarkLabel = bookmark.title.isEmpty ? "Bookmark" : bookmark.title
                    BookmarkRow(bookmark: bookmark, chapter: entry.chapterIndex(at: bookmark.positionSeconds).map { entry.book.chapters[$0].title }) {
                        play(entry, from: bookmark.positionSeconds, label: bookmarkLabel)
                    }
                    .disabled(!canPlay)
                    .unavailable(!canPlay)
                    .background(Theme.background)
                    .rowSwipeActions(trailing: [SwipeAction.destructive("Delete Bookmark") {
                        store.delete(Bookmark.self, id: bookmark.id)
                    }])
                    Divider()
                }
            }
        }
    }
}

struct PDFDocumentRef: Identifiable {
    let url: URL
    var id: URL { url }
}

struct ChapterRow: View {
    let chapter: MediaChapter
    let isCurrent: Bool
    let isPast: Bool
    let speed: Double
    var tint = Theme.audiobookAccent
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text("\(chapter.id + 1)")
                    .font(AppFont.time)
                    .foregroundStyle(Theme.textTertiary)
                    .frame(minWidth: 26, alignment: .trailing)
                Text(chapter.title)
                    .font(isCurrent ? AppFont.rowTitle : .subheadline)
                    .foregroundStyle(isCurrent ? tint : (isPast ? Theme.textSecondary : Theme.textPrimary))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if isCurrent {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.caption)
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                }
                Text(Formatters.duration(max(0, chapter.endSeconds - chapter.startSeconds) / max(0.5, speed)))
                    .font(AppFont.time)
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(.vertical, 11)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Chapter \(chapter.id + 1), \(chapter.title)")
        .accessibilityValue(isCurrent ? "Current chapter" : Formatters.clock(chapter.startSeconds))
        .accessibilityHint("Plays from this chapter")
        .feedback(self)
    }
}

struct BookmarkRow: View {
    let bookmark: Bookmark
    let chapter: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: bookmark.endPositionSeconds == nil ? "bookmark.fill" : "scissors")
                    .foregroundStyle(Theme.audiobookAccent)
                    .frame(width: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(bookmark.title.isEmpty ? (bookmark.endPositionSeconds == nil ? "Bookmark" : "Clip") : bookmark.title)
                        .font(AppFont.rowTitle)
                    if !bookmark.note.isEmpty {
                        Text(bookmark.note)
                            .font(.subheadline)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(3)
                    }
                    Text([chapter, bookmark.createdAt.formatted(date: .abbreviated, time: .omitted)].compactMap(\.self).joined(separator: " · "))
                        .font(AppFont.rowDetail)
                        .foregroundStyle(Theme.textTertiary)
                }
                Spacer(minLength: 8)
                Text(timeLabel)
                    .font(AppFont.time)
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(.vertical, 10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Plays from this bookmark")
        .feedback(self)
    }

    private var timeLabel: String {
        if let end = bookmark.endPositionSeconds {
            return "\(Formatters.clock(bookmark.positionSeconds))–\(Formatters.clock(end))"
        }
        return Formatters.clock(bookmark.positionSeconds)
    }
}

struct RatingStars: View {
    let rating: Int?
    let onChange: (Int?) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(1...5, id: \.self) { star in
                Button {
                    onChange(rating == star ? nil : star)
                } label: {
                    Image(systemName: star <= (rating ?? 0) ? "star.fill" : "star")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(star <= (rating ?? 0) ? Theme.audiobookAccent : Theme.textTertiary)
                        .frame(width: 22, height: 28)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Your rating")
        .accessibilityValue(rating.map { "\($0) of 5 stars" } ?? "Not rated")
        .accessibilityAdjustableAction { direction in
            let current = rating ?? 0
            switch direction {
            case .increment: onChange(min(5, current + 1))
            case .decrement: onChange(current <= 1 ? nil : current - 1)
            @unknown default: break
            }
        }
        .feedback(self)
    }
}
