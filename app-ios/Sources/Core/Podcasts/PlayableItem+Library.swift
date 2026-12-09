import Foundation

extension PlayableItem {
    /// Episode playable whose duration, loudness and chapters prefer what the downloaded file measured.
    static func make(
        episode: Episode,
        podcast: Podcast?,
        state: MediaState?,
        local: LocalMedia?,
        mirror: EpisodeMirror? = nil,
        settings: AppSettings
    ) -> PlayableItem {
        let adSkips = HostDownloadDecision.effectiveAdSkips(mirror: mirror, local: local, settings: settings, podcast: podcast)
        let transcriptKey = mirror?.hasTranscript == true
            ? HostDownloadDecision.mirrorTranscriptKey(episodeId: episode.id)
            : nil
        let artwork = ArtworkKeys.episodeArtworkURLs(
            episodeArtworkUrl: episode.artworkUrl,
            podcastArtworkUrl: podcast?.artworkUrl
        )
        return PlayableItem(
            id: episode.id,
            mediaKind: .episode,
            title: episode.title,
            subtitle: podcast?.title ?? "Podcast",
            author: podcast?.author ?? "",
            podcastId: episode.podcastId,
            durationSeconds: local?.trueDurationSeconds ?? (mirror?.durationSeconds ?? 0 > 0 ? mirror!.durationSeconds : episode.durationSeconds),
            sampleRateHz: 44100,
            integratedLufs: local?.measuredLufs ?? mirror?.integratedLufs,
            chapters: local?.localChapters ?? [],
            skipSegments: adSkips,
            mediaKey: nil,
            remoteAudioURL: URL(string: episode.audioUrl),
            coverKey: nil,
            artworkURL: artwork.primary,
            fallbackArtworkURL: artwork.fallback,
            pdfKey: nil,
            transcriptKey: transcriptKey,
            summary: episode.summary,
            audioSizeBytes: episode.audioSizeBytes,
            initialPositionSeconds: state?.isFinished == true ? 0 : state?.positionSeconds ?? 0,
            effectiveConfig: settings.effectiveConfig(for: podcast, state: state),
            allowsCellular: settings.allowsCellular(podcast: podcast, state: state)
        )
    }

    static func make(audiobook: Audiobook, state: MediaState?, local: LocalMedia?, settings: AppSettings) -> PlayableItem {
        PlayableItem(
            id: audiobook.id,
            mediaKind: .audiobook,
            title: audiobook.title,
            subtitle: audiobook.primarySeries ?? audiobook.primaryAuthor,
            author: audiobook.primaryAuthor,
            podcastId: nil,
            durationSeconds: local?.trueDurationSeconds ?? audiobook.durationSeconds,
            sampleRateHz: audiobook.sampleRateHz,
            integratedLufs: audiobook.integratedLufs ?? local?.measuredLufs,
            chapters: audiobook.chapters.isEmpty ? local?.localChapters ?? [] : audiobook.chapters,
            skipSegments: [],
            mediaKey: audiobook.audioKey,
            remoteAudioURL: nil,
            coverKey: audiobook.coverKey,
            artworkURL: nil,
            pdfKey: audiobook.pdfKey,
            transcriptKey: audiobook.transcriptKey,
            summary: audiobook.description,
            audioSizeBytes: audiobook.audioSizeBytes,
            initialPositionSeconds: state?.isFinished == true ? 0 : state?.positionSeconds ?? 0,
            effectiveConfig: settings.effectiveConfig(for: audiobook, state: state),
            allowsCellular: settings.allowsCellular(override: state?.overrides.cellularOverride ?? .inherit)
        )
    }
}
