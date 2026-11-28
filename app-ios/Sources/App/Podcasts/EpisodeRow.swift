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
/// pill (download progress, downloaded, playing), and swipe actions for Play Next, played and downloads.
struct EpisodeRow: View {
    @Environment(LocalStore.self) private var store
    @Environment(DownloadCenter.self) private var downloadCenter

    let item: PlayableItem
    let publishedAt: Date?
    let state: MediaState?
    let local: LocalMedia?
    var showsPodcastTitle = false
    var isActive = false
    var isPlaying = false
    let progressSlot: DownloadProgressSlot
    let onPlay: () -> Void
    let onQueueNext: () -> Void
    let onDownload: () -> Void
    let onRemoveDownload: () -> Void

    private var isPlayed: Bool { state?.isFinished == true }
    private var isDownloaded: Bool { local?.state == .downloaded }
    private var position: Double { isPlayed ? 0 : state?.positionSeconds ?? 0 }

    var body: some View {
        Button(action: onPlay) {
            HStack(alignment: .top, spacing: 12) {
                CoverArtworkView(
                    key: item.coverKey ?? item.artworkURL?.absoluteString,
                    downloadCenter: downloadCenter,
                    cornerRadius: Theme.tinyCornerRadius,
                    placeholderSymbol: item.mediaKind == .audiobook ? "book.closed.fill" : "dot.radiowaves.left.and.right",
                    tint: item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent
                )
                .frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 4) {
                    if showsPodcastTitle {
                        Text(item.subtitle)
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                    Text(item.title)
                        .font(AppFont.rowTitle)
                        .foregroundStyle(isPlayed ? Theme.textTertiary : Theme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(metaLine)
                        .font(AppFont.rowDetail)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                    if position > 0, item.durationSeconds > 0 {
                        ProgressView(value: min(1, position / item.durationSeconds))
                            .tint(isActive ? Theme.accent : Theme.textTertiary)
                            .frame(maxWidth: 160)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                EpisodeStatusPill(
                    isActive: isActive,
                    isPlaying: isPlaying,
                    isDownloaded: isDownloaded,
                    isFailed: local?.state == .failed,
                    progressSlot: progressSlot
                )
            }
            .padding(.vertical, 10)
            .padding(.horizontal, Theme.margin)
            .background(isActive ? Theme.accent.opacity(0.08) : Theme.background)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint("Plays the episode")
        .rowSwipeActions(
            leading: [SwipeAction(title: "Play Next", systemImage: "text.line.first.and.arrowtriangle.forward", tint: Theme.accent, action: onQueueNext)],
            trailing: trailingActions,
            fullSwipe: true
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
        else if isDownloaded { parts.append("Downloaded") }
        else if local?.state == .failed { parts.append("Download failed") }
        return parts.joined(separator: ", ")
    }

    private func togglePlayed() {
        let markPlayed = !isPlayed
        let itemId = item.id
        store.updateMediaState(id: itemId, kind: item.mediaKind) { state in
            state.isFinished = markPlayed
            state.finishedAt = markPlayed ? .now : nil
            if markPlayed { state.positionSeconds = 0 }
        }
        if markPlayed {
            store.modify(Playlist.self, id: Playlist.queueID) { queue in
                queue.itemIds.removeAll { $0 == itemId }
                queue.updatedAt = .now
            }
        }
    }
}

private struct EpisodeStatusPill: View {
    let isActive: Bool
    let isPlaying: Bool
    let isDownloaded: Bool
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
            } else if isDownloaded {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Theme.textTertiary)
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
