import Feedback
import SwiftUI

enum AudiobookFilter: String, CaseIterable, Identifiable {
    case inProgress
    case downloaded
    case all
    case unstarted
    case finished
    case archived
    case series

    var id: String { rawValue }

    var label: String {
        switch self {
        case .inProgress: "In Progress"
        case .downloaded: "Downloaded"
        case .all: "All"
        case .unstarted: "Unstarted"
        case .finished: "Finished"
        case .archived: "Archived"
        case .series: "Series"
        }
    }

    func includes(_ entry: AudiobookEntry) -> Bool {
        switch self {
        case .inProgress: entry.isInProgress
        case .downloaded: entry.isDownloaded
        case .all: true
        case .unstarted: entry.isUnstarted
        case .finished: entry.isFinished
        case .archived: entry.isArchived
        case .series: !entry.book.series.isEmpty
        }
    }
}

enum AudiobookLayout: String {
    case list
    case grid
}

struct AudiobookRoute: Hashable {
    let id: String
}

/// `"A Song of Ice and Fire #2"` → name + position, so series sort by reading order.
struct SeriesTag: Hashable {
    let name: String
    let position: Double?

    init(_ raw: String) {
        if let hash = raw.lastIndex(of: "#"), let number = Double(raw[raw.index(after: hash)...].trimmingCharacters(in: .whitespaces)) {
            name = raw[..<hash].trimmingCharacters(in: .whitespaces)
            position = number
        } else {
            name = raw.trimmingCharacters(in: .whitespaces)
            position = nil
        }
    }

    var positionLabel: String? {
        guard let position else { return nil }
        return position == position.rounded() ? "#\(Int(position))" : "#\(position.formatted())"
    }
}

struct AudiobooksTabView: View {
    let onPlay: (PlayableItem) -> Void
    let onQueueNext: (PlayableItem) -> Void
    let downloadCenter: DownloadCenter
    let activeMediaId: String?
    let isPlaying: Bool
    /// Jump inside a book (chapters, bookmarks). Defaults to `onPlay` with a start position.
    var onPlayFrom: ((PlayableItem, Double) -> Void)?

    @Environment(LocalStore.self) private var store
    @Environment(PlayerSession.self) private var session
    @Observe(AudiobookEntry.all, async: true) private var entries
    @Observe(AppSettings.current, async: true) private var settings

    @AppStorage("audiobooks.filter") private var filter: AudiobookFilter = .inProgress
    @AppStorage("audiobooks.layout") private var layout: AudiobookLayout = .list
    @State private var query = ""

    var body: some View {
        let visible = visibleEntries
        GeometryReader { geometry in
            let columns = LibraryColumns(geometry)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    filterChips
                        .frame(maxWidth: columns.fold?.minX)
                    if entries.isEmpty {
                        ContentUnavailableView(
                            "No Audiobooks Yet",
                            systemImage: "books.vertical",
                            description: Text("Import your library with `bun run audiobooks import ~/Downloads/audiobooks`.")
                        )
                        .padding(.top, 60)
                    } else if visible.isEmpty {
                        emptyFilterState
                    } else if filter == .series {
                        seriesSections(visible, columns: columns)
                    } else if layout == .grid {
                        grid(visible, columns: columns)
                    } else {
                        list(visible, columns: columns)
                    }
                }
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.immediately)
            .safeAreaBar(edge: .top) {
                header
                    .frame(maxWidth: columns.fold?.minX)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .tabRoot("Audiobooks", hidesNavigationBar: true)
        .navigationDestination(for: AudiobookRoute.self) { route in
            AudiobookDetailView(
                bookId: route.id,
                downloadCenter: downloadCenter,
                activeMediaId: activeMediaId,
                isPlaying: isPlaying,
                onPlay: onPlay,
                onQueueNext: onQueueNext,
                onPlayFrom: onPlayFrom
            )
        }
        .onAppear {
            if filter == .inProgress, !entries.isEmpty, !entries.contains(where: \.isInProgress) { filter = .all }
        }
        .onChange(of: entries.isEmpty) { _, isEmpty in
            if !isEmpty, filter == .inProgress, !entries.contains(where: \.isInProgress) { filter = .all }
        }
        .feedback(self)
    }

    private var visibleEntries: [AudiobookEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = entries.filter { entry in
            guard filter.includes(entry) else { return false }
            guard !needle.isEmpty else { return true }
            let book = entry.book
            return book.title.lowercased().contains(needle)
                || book.authors.contains { $0.lowercased().contains(needle) }
                || book.narrators.contains { $0.lowercased().contains(needle) }
                || book.series.contains { $0.lowercased().contains(needle) }
        }
        switch filter {
        case .inProgress:
            return filtered.sorted { ($0.state?.lastHeardAt ?? .distantPast) > ($1.state?.lastHeardAt ?? .distantPast) }
        case .finished:
            return filtered.sorted { ($0.state?.finishedAt ?? .distantPast) > ($1.state?.finishedAt ?? .distantPast) }
        case .archived:
            return filtered.sorted { ($0.state?.updatedAt ?? .distantPast) > ($1.state?.updatedAt ?? .distantPast) }
        case .downloaded:
            return filtered.sorted { ($0.local?.downloadedAt ?? .distantPast) > ($1.local?.downloadedAt ?? .distantPast) }
        default:
            return filtered
        }
    }

    /// Search and the layout toggle share the top row in place of a navigation bar (AGENTS.md › UX › Tab roots).
    private var header: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                SearchField(text: $query, prompt: "Title, author, narrator, series")
                Button {
                    withAnimation(.snappy) { layout = layout == .list ? .grid : .list }
                } label: {
                    Label(layout == .list ? "Grid" : "List", systemImage: layout == .list ? "square.grid.2x2" : "list.bullet")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .feedback("Layout Toggle", data: layout.rawValue)
            }
            .padding(.horizontal, Theme.margin)
            .padding(.vertical, 6)
        }
    }

    private var filterChips: some View {
        var counts: [AudiobookFilter: Int] = [.all: entries.count]
        for entry in entries {
            if entry.isInProgress { counts[.inProgress, default: 0] += 1 }
            if entry.isDownloaded { counts[.downloaded, default: 0] += 1 }
            if entry.isUnstarted { counts[.unstarted, default: 0] += 1 }
            if entry.isFinished { counts[.finished, default: 0] += 1 }
            if entry.isArchived { counts[.archived, default: 0] += 1 }
            if !entry.book.series.isEmpty { counts[.series, default: 0] += 1 }
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(AudiobookFilter.allCases) { option in
                    FilterChip(label: option.label, count: counts[option, default: 0], isSelected: filter == option) {
                        withAnimation(.snappy) { filter = option }
                    }
                }
            }
            .padding(.horizontal, Theme.margin)
        }
        .padding(.vertical, 4)
        .clipped()
        .feedback("Filter Chips", data: filter.rawValue)
    }

    private var emptyFilterState: some View {
        Group {
            if query.isEmpty {
                ContentUnavailableView(
                    "Nothing \(filter.label)",
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text("Books show up here as you listen, download, and finish them.")
                )
            } else {
                ContentUnavailableView.search(text: query)
            }
        }
        .padding(.top, 40)
    }

    private func list(_ visible: [AudiobookEntry], columns: LibraryColumns) -> some View {
        LazyVGrid(columns: columns.rows(), spacing: 2) {
            ForEach(visible) { entry in
                row(entry)
            }
        }
    }

    private func row(_ entry: AudiobookEntry) -> some View {
        NavigationLink(value: AudiobookRoute(id: entry.id)) {
            AudiobookRow(
                entry: entry,
                settings: settings,
                downloadCenter: downloadCenter,
                isActive: entry.id == activeMediaId,
                isPlaying: isPlaying && entry.id == activeMediaId
            )
        }
        .buttonStyle(.plain)
        .background(Theme.background)
        .rowSwipeActions(
            leading: [SwipeAction(title: "Play Next", systemImage: "text.line.first.and.arrowtriangle.forward", tint: Theme.accent) {
                onQueueNext(entry.playableItem(settings: settings))
            }],
            trailing: [
                SwipeAction(
                    title: entry.isFinished ? "Mark Unfinished" : "Mark Finished",
                    systemImage: entry.isFinished ? "arrow.uturn.backward" : "checkmark.circle",
                    tint: Theme.success
                ) {
                    session.setPlayed(!entry.isFinished, id: entry.id, kind: .audiobook)
                },
                SwipeAction(
                    title: entry.isArchived ? "Unarchive" : "Archive",
                    systemImage: entry.isArchived ? "tray.and.arrow.up" : "archivebox",
                    tint: Theme.warning
                ) {
                    session.setArchived(!entry.isArchived, id: entry.id, kind: .audiobook)
                },
            ] + downloadSwipe(entry)
        )
        .contextMenu { menu(entry) }
    }

    private func downloadSwipe(_ entry: AudiobookEntry) -> [SwipeAction] {
        if entry.isDownloaded {
            return [SwipeAction.destructive("Remove Download") {
                downloadCenter.removeLocalFile(mediaId: entry.id, kind: .audiobook)
            }]
        }
        if entry.local?.state == .downloading || downloadCenter.isDownloading(entry.id) {
            return [SwipeAction(title: "Cancel Download", systemImage: "xmark", tint: Theme.warning) {
                downloadCenter.cancelDownload(mediaId: entry.id)
            }]
        }
        return [SwipeAction(title: "Download", systemImage: "arrow.down", tint: Theme.voiceBoost) {
            downloadCenter.download(item: entry.playableItem(settings: settings), manual: true, allowCellularOverride: false)
        }]
    }

    @ViewBuilder
    private func menu(_ entry: AudiobookEntry) -> some View {
        Button(entry.isInProgress ? "Resume" : "Play", systemImage: "play.fill") {
            onPlay(entry.playableItem(settings: settings))
        }
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            onQueueNext(entry.playableItem(settings: settings))
        }
        Divider()
        if entry.isDownloaded {
            Button("Remove Download", systemImage: "trash", role: .destructive) {
                downloadCenter.removeLocalFile(mediaId: entry.id, kind: .audiobook)
            }
        } else if entry.local?.state != .downloading && !downloadCenter.isDownloading(entry.id) {
            Button("Download", systemImage: "arrow.down.circle") {
                downloadCenter.download(item: entry.playableItem(settings: settings), manual: true, allowCellularOverride: false)
            }
        }
        Button(entry.isPinned ? "Unpin" : "Keep Offline", systemImage: entry.isPinned ? "pin.slash" : "pin") {
            downloadCenter.setPinned(!entry.isPinned, mediaId: entry.id, kind: .audiobook)
        }
        Button(entry.isFinished ? "Mark Unfinished" : "Mark Finished", systemImage: entry.isFinished ? "arrow.uturn.backward" : "checkmark.circle") {
            session.setPlayed(!entry.isFinished, id: entry.id, kind: .audiobook)
        }
        Button(entry.isArchived ? "Unarchive" : "Archive", systemImage: entry.isArchived ? "tray.and.arrow.up" : "archivebox") {
            session.setArchived(!entry.isArchived, id: entry.id, kind: .audiobook)
        }
    }

    private func grid(_ visible: [AudiobookEntry], columns: LibraryColumns) -> some View {
        LazyVGrid(columns: columns.covers, spacing: 18) {
            ForEach(visible) { entry in
                NavigationLink(value: AudiobookRoute(id: entry.id)) {
                    AudiobookCard(
                        entry: entry,
                        settings: settings,
                        downloadCenter: downloadCenter,
                        isActive: entry.id == activeMediaId,
                        isPlaying: isPlaying && entry.id == activeMediaId
                    )
                }
                .buttonStyle(.plain)
                .contextMenu { menu(entry) }
            }
        }
        .padding(.horizontal, Theme.margin)
    }

    private func seriesSections(_ visible: [AudiobookEntry], columns: LibraryColumns) -> some View {
        let groups = Dictionary(grouping: visible) { SeriesTag($0.book.series[0]).name }
            .map { name, books in
                (name: name, books: books.sorted { (SeriesTag($0.book.series[0]).position ?? .infinity) < (SeriesTag($1.book.series[0]).position ?? .infinity) })
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return LazyVStack(alignment: .leading, spacing: 18) {
            ForEach(groups, id: \.name) { group in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(group.name)
                            .font(AppFont.sectionTitle)
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        Text(group.books.count == 1 ? "1 book" : "\(group.books.count) books")
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.horizontal, Theme.margin)
                    list(group.books, columns: columns)
                }
            }
        }
    }
}

// MARK: - Row & Card

struct FilterChip: View {
    let label: String
    let count: Int
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Group {
            if isSelected {
                Button(action: action) { content }
                    .prominentButton(tint: Theme.audiobookAccent)
                    .buttonBorderShape(.capsule)
                    .font(AppFont.chip)
            } else {
                Button(action: action) { content }
                    .chipButton()
            }
        }
        .accessibilityLabel(label)
        .accessibilityValue("\(count) books")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .feedback(self)
    }

    private var content: some View {
        HStack(spacing: 5) {
            Text(label)
            Text("\(count)")
                .monospacedDigit()
                .opacity(0.65)
        }
    }
}

struct AudiobookRow: View {
    let entry: AudiobookEntry
    let settings: AppSettings
    let downloadCenter: DownloadCenter
    let isActive: Bool
    let isPlaying: Bool

    var body: some View {
        HStack(spacing: 12) {
            CoverArtworkView(audiobook: entry.book, downloadCenter: downloadCenter)
                .frame(width: 64, height: 64)
                .overlay(alignment: .bottomTrailing) {
                    if isActive { NowPlayingGlyph(isPlaying: isPlaying).padding(4) }
                }
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.book.title)
                    .font(AppFont.rowTitle)
                    .foregroundStyle(entry.isArchived ? Theme.textSecondary : Theme.textPrimary)
                    .lineLimit(2)
                Text(entry.book.authors.joined(separator: ", "))
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if let series = entry.book.primarySeries {
                        SeriesBadge(series: series)
                    }
                    Text(entry.remainingLabel(settings: settings))
                        .font(AppFont.rowDetail)
                        .foregroundStyle(entry.isFinished ? Theme.success : Theme.textSecondary)
                        .monospacedDigit()
                    Spacer(minLength: 0)
                    DownloadStatusIcon(entry: entry, progressSlot: downloadCenter.progressSlot(for: entry.id))
                }
                if entry.isInProgress {
                    ProgressCapsule(progress: entry.progress, tint: Theme.audiobookAccent)
                        .padding(.top, 2)
                }
            }
        }
        .padding(.horizontal, Theme.margin)
        .padding(.vertical, 10)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityValue(accessibilityValue)
        .feedback(self)
    }

    private var accessibilityValue: String {
        var parts = [entry.remainingLabel(settings: settings)]
        if entry.isInProgress { parts.append("\(Int(entry.progress * 100)) percent") }
        if entry.isDownloaded { parts.append("Downloaded") }
        if entry.isPinned { parts.append("Kept offline") }
        if isActive { parts.append(isPlaying ? "Now playing" : "Paused") }
        return parts.joined(separator: ", ")
    }
}

struct AudiobookCard: View {
    let entry: AudiobookEntry
    let settings: AppSettings
    let downloadCenter: DownloadCenter
    let isActive: Bool
    let isPlaying: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverArtworkView(audiobook: entry.book, downloadCenter: downloadCenter, cornerRadius: Theme.cornerRadius, targetPixels: 600)
                .feedback("Artwork", data: entry.id)
                .overlay(alignment: .topTrailing) {
                    DownloadStatusIcon(entry: entry, progressSlot: downloadCenter.progressSlot(for: entry.id), onArtwork: true)
                        .padding(6)
                }
                .overlay(alignment: .bottomLeading) {
                    if isActive { NowPlayingGlyph(isPlaying: isPlaying).padding(8) }
                }
            if entry.isInProgress {
                ProgressCapsule(progress: entry.progress, tint: Theme.audiobookAccent)
            }
            Text(entry.book.title)
                .font(AppFont.rowTitle)
                .foregroundStyle(entry.isArchived ? Theme.textSecondary : Theme.textPrimary)
                .lineLimit(2)
            Text(entry.book.primaryAuthor)
                .font(AppFont.rowDetail)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
            Text(entry.remainingLabel(settings: settings))
                .font(AppFont.rowDetail)
                .foregroundStyle(entry.isFinished ? Theme.success : Theme.textTertiary)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .feedback(self)
    }
}

struct SeriesBadge: View {
    let series: String

    var body: some View {
        let tag = SeriesTag(series)
        Text([tag.name, tag.positionLabel].compactMap(\.self).joined(separator: " "))
            .font(AppFont.badge)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(Theme.audiobookAccent)
            .background(Theme.audiobookAccent.opacity(0.14), in: .capsule)
            .layoutPriority(-1)
    }
}

struct ProgressCapsule: View {
    let progress: Double
    let tint: Color

    var body: some View {
        let clamped = min(1, max(0, progress))
        Capsule()
            .fill(Theme.separator)
            .frame(height: 3)
            .overlay {
                Capsule()
                    .fill(tint)
                    .scaleEffect(x: clamped, y: 1, anchor: .leading)
            }
            .clipShape(.capsule)
            .accessibilityHidden(true)
    }
}

/// Only in-flight, failed, and Keep Offline: "downloaded" is implied and never gets a badge.
struct DownloadStatusIcon: View {
    let entry: AudiobookEntry
    let progressSlot: DownloadProgressSlot
    var onArtwork = false

    var body: some View {
        if progressSlot.fraction != nil || entry.isPinned || entry.local?.state == .failed {
            if onArtwork {
                icon
                    .padding(6)
                    .background(Color.black.opacity(0.65), in: .circle)
            } else {
                icon
            }
        }
    }

    private var icon: some View {
        Group {
            if let progress = progressSlot.fraction {
                ProgressView(value: progress)
                    .progressViewStyle(.circular)
                    .controlSize(.mini)
                    .tint(Theme.voiceBoost)
                    .accessibilityLabel("Downloading \(Int(progress * 100)) percent")
            } else if entry.isPinned {
                Image(systemName: "pin.fill")
                    .foregroundStyle(Theme.audiobookAccent)
                    .accessibilityLabel(entry.isDownloaded ? "Kept offline" : "Will download")
            } else if entry.local?.state == .failed {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(Theme.destructive)
                    .accessibilityLabel("Download failed")
            }
        }
        .font(.system(size: 13, weight: .semibold))
    }
}

struct NowPlayingGlyph: View {
    let isPlaying: Bool

    var body: some View {
        Image(systemName: "waveform")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(Theme.onAccent)
            .symbolEffect(.variableColor.iterative, isActive: isPlaying)
            .padding(5)
            .background(Theme.accent, in: .circle)
            .accessibilityLabel(isPlaying ? "Now playing" : "Paused")
    }
}

// MARK: - Actions

@MainActor
enum AudiobookActions {
    static func setRating(_ rating: Int?, id: String, store: LocalStore) {
        store.updateMediaState(id: id, kind: .audiobook) { $0.rating = rating }
    }
}
