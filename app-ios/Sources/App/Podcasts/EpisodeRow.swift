import Feedback
import SwiftUI

/// Square artwork with an SF Symbol stand-in while loading or when a show has no image.
struct PodcastArtwork: View {
    let url: URL?
    var size: CGFloat = 52
    var placeholder = "dot.radiowaves.left.and.right"

    var body: some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    Theme.surfaceRaised
                    Image(systemName: placeholder)
                        .font(.system(size: size * 0.38, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size > 80 ? Theme.smallCornerRadius : Theme.tinyCornerRadius))
        .accessibilityHidden(true)
    }
}

/// Overcast-style episode row: artwork, title, date with speed-adjusted time left, progress bar, a status
/// pill (download progress, failure, playing), and swipe actions for Play Next, played and downloads.
/// Tapping the row opens its details; the artwork is the quick play control.
struct EpisodeRow: View, Equatable {
    @Environment(LocalStore.self) private var store
    @Environment(PlayerSession.self) private var session
    @Environment(DownloadCenter.self) private var downloadCenter
    @Environment(\.openMedia) private var openMedia

    let item: PlayableItem
    let publishedAt: Date?
    let state: MediaState?
    let local: LocalMedia?
    var showsPodcastTitle = false
    var isActive = false
    var isPlaying = false
    var surface: Color = Theme.background
    var horizontalPadding: CGFloat = Theme.margin
    var verticalPadding: CGFloat = 10
    var artworkSize: CGFloat = 52
    var artworkCornerRadius: CGFloat = Theme.tinyCornerRadius
    let progressSlot: DownloadProgressSlot
    let onPlay: () -> Void
    let onQueueNext: () -> Void
    let onDownload: () -> Void
    let onRemoveDownload: () -> Void

    nonisolated static func == (lhs: EpisodeRow, rhs: EpisodeRow) -> Bool {
        lhs.item == rhs.item
            && lhs.publishedAt == rhs.publishedAt
            && lhs.state == rhs.state
            && lhs.local == rhs.local
            && lhs.showsPodcastTitle == rhs.showsPodcastTitle
            && lhs.isActive == rhs.isActive
            && lhs.isPlaying == rhs.isPlaying
            && lhs.surface == rhs.surface
            && lhs.horizontalPadding == rhs.horizontalPadding
            && lhs.verticalPadding == rhs.verticalPadding
            && lhs.artworkSize == rhs.artworkSize
            && lhs.artworkCornerRadius == rhs.artworkCornerRadius
            && lhs.progressSlot === rhs.progressSlot
    }

    private var isPlayed: Bool { state?.isFinished == true }
    private var isArchived: Bool { state?.isArchived == true }
    private var isDone: Bool { isPlayed || isArchived }
    private var isDownloaded: Bool { local?.state == .downloaded }
    private var position: Double { isDone ? 0 : state?.positionSeconds ?? 0 }

    var body: some View {
        let canPlay = downloadCenter.canPlay(local)
        HStack(alignment: .top, spacing: 12) {
            Button(action: onPlay) {
                CoverArtworkView(
                    key: item.coverKey ?? item.artworkURL?.absoluteString,
                    downloadCenter: downloadCenter,
                    cornerRadius: artworkCornerRadius,
                    placeholderSymbol: item.mediaKind == .audiobook ? "book.closed.fill" : "dot.radiowaves.left.and.right",
                    tint: item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent
                )
                .frame(width: artworkSize, height: artworkSize)
            }
            .buttonStyle(.plain)
            .disabled(!canPlay)
            .accessibilityHidden(true)

            Button { openMedia(item) } label: {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        if showsPodcastTitle {
                            Text(item.subtitle)
                                .font(AppFont.rowDetail)
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                        }
                        Text(item.title)
                            .font(AppFont.rowTitle)
                            .foregroundStyle(isDone ? Theme.textTertiary : isActive ? Theme.accent : Theme.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(metaLine)
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                        if position > 0, item.durationSeconds > 0 {
                            ProgressCapsule(progress: position / item.durationSeconds, tint: isActive ? Theme.accent : Theme.podcastAccent)
                                .frame(maxWidth: 160)
                                .padding(.top, 2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    EpisodeStatusPill(
                        isActive: isActive,
                        isPlaying: isPlaying,
                        isFailed: local?.state == .failed,
                        progressSlot: progressSlot
                    )
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .unavailable(!canPlay)
        .padding(.vertical, verticalPadding)
        .padding(.horizontal, horizontalPadding)
        .background(surface.overlay(isActive ? Theme.accent.opacity(0.08) : .clear))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint(item.mediaKind == .audiobook ? "Opens book details" : "Opens episode details")
        .accessibilityAction { openMedia(item) }
        .accessibilityAction(named: isPlaying ? "Pause" : "Play") { if canPlay { onPlay() } }
        .contextMenu {
            if canPlay {
                Button(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.fill" : "play.fill", action: onPlay)
            }
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward", action: onQueueNext)
            Divider()
            Button(isPlayed ? "Mark Unplayed" : "Mark Played", systemImage: isPlayed ? "circle" : "checkmark.circle", action: togglePlayed)
            Button(isArchived ? "Unarchive" : "Archive", systemImage: isArchived ? "tray.and.arrow.up" : "archivebox", action: toggleArchived)
            if isDownloaded || local?.state == .downloading || local?.state == .queued {
                Button("Delete Download", systemImage: "trash", role: .destructive, action: onRemoveDownload)
            } else {
                Button("Download", systemImage: "arrow.down.circle", action: onDownload)
            }
        }
        .rowSwipeActions(
            leading: [SwipeAction(title: "Play Next", systemImage: "text.line.first.and.arrowtriangle.forward", tint: Theme.accent, action: onQueueNext)],
            trailing: trailingActions
        )
        .feedback(self)
    }

    private var trailingActions: [SwipeAction] {
        var actions = [
            SwipeAction(
                title: isPlayed ? "Mark Unplayed" : "Mark Played",
                systemImage: isPlayed ? "circle" : "checkmark.circle",
                tint: Theme.success,
                action: togglePlayed
            ),
            SwipeAction(
                title: isArchived ? "Unarchive" : "Archive",
                systemImage: isArchived ? "tray.and.arrow.up" : "archivebox",
                tint: Theme.warning,
                action: toggleArchived
            ),
        ]
        if isDownloaded || local?.state == .downloading || local?.state == .queued {
            actions.append(.destructive("Delete Download", action: onRemoveDownload))
        } else {
            actions.append(SwipeAction(title: "Download", systemImage: "arrow.down.circle", tint: Theme.voiceBoost, action: onDownload))
        }
        return actions
    }

    private var metaLine: String {
        var parts: [String] = []
        if let publishedAt, publishedAt > .distantPast {
            parts.append(publishedAt.formatted(Calendar.current.isDate(publishedAt, equalTo: .now, toGranularity: .year)
                ? .dateTime.month(.abbreviated).day()
                : .dateTime.month(.abbreviated).day().year()))
        }
        if isPlayed {
            parts.append("Played")
        } else if isArchived {
            parts.append("Archived")
        } else if item.durationSeconds > 0 {
            let remaining = max(0, item.durationSeconds - position)
            parts.append(position > 0
                ? Formatters.remaining(remaining, rate: item.effectiveConfig.speed)
                : Formatters.duration(remaining / max(0.5, item.effectiveConfig.speed)))
        }
        return parts.joined(separator: " · ")
    }

    private var accessibilityText: String {
        var parts = [item.title]
        if showsPodcastTitle { parts.insert(item.subtitle, at: 0) }
        parts.append(metaLine)
        if isActive { parts.append(isPlaying ? "Now playing" : "Paused") }
        if local?.state == .downloading { parts.append("Downloading") }
        else if local?.state == .failed { parts.append("Download failed") }
        return parts.joined(separator: ", ")
    }

    private func togglePlayed() {
        session.setPlayed(!isPlayed, id: item.id, kind: item.mediaKind)
    }

    private func toggleArchived() {
        session.setArchived(!isArchived, id: item.id, kind: item.mediaKind)
    }
}

private struct EpisodeStatusPill: View {
    let isActive: Bool
    let isPlaying: Bool
    let isFailed: Bool
    let progressSlot: DownloadProgressSlot

    var body: some View {
        Group {
            if isActive {
                Image(systemName: isPlaying ? "waveform" : "pause.fill")
                    .symbolEffect(.variableColor.iterative, isActive: isPlaying)
                    .foregroundStyle(Theme.accent)
            } else if let progress = progressSlot.fraction {
                ProgressView(value: progress)
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                    .tint(Theme.accent)
            } else if isFailed {
                Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.warning)
            }
        }
        .font(.system(size: 15, weight: .semibold))
        .frame(width: 24, height: 24)
        .padding(.top, 2)
        .accessibilityHidden(true)
    }
}
