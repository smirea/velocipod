import Feedback
import SwiftUI

enum EpisodeFilter: String, CaseIterable, Identifiable {
    case unplayed = "Unplayed"
    case all = "All"
    case archive = "Archive"

    var id: String { rawValue }
}

/// One show: header, Unplayed / All / Archive switcher, and its episodes in the show's sort order.
/// Archive reads the feed's back catalog from the server; picking an item stores it as an episode.
struct PodcastDetailView: View {
    let podcastId: String
    let actions: PodcastPlaybackActions

    @Observe private var podcast: Podcast?
    @Observe private var episodes: [Episode]
    @Observe(MediaState.all, async: true) private var states
    @Observe(LocalMedia.all, async: true) private var localMedia
    @Observe(AppSettings.current, async: true) private var settings

    @State private var filter: EpisodeFilter = .unplayed
    @State private var archive: [ArchiveEpisode]?
    @State private var archiveError: String?
    @State private var showingSettings = false
    @State private var showsFullDescription = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openMedia) private var openMedia

    init(podcastId: String, actions: PodcastPlaybackActions) {
        self.podcastId = podcastId
        self.actions = actions
        _podcast = Observe(Podcast.byId(podcastId))
        _episodes = Observe(Episode.forPodcast(podcastId))
    }

    var body: some View {
        let stateById = Dictionary(states.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let localById = Dictionary(localMedia.map { ($0.mediaId, $0) }, uniquingKeysWith: { a, _ in a })

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let podcast {
                    header(podcast, unplayed: episodes.count { !isPlayed($0.id, stateById) })
                }
                Picker("Episodes", selection: $filter) {
                    ForEach(EpisodeFilter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, Theme.margin)
                .padding(.vertical, 12)

                switch filter {
                case .unplayed, .all:
                    storedEpisodes(stateById: stateById, localById: localById)
                case .archive:
                    archiveEpisodes(stateById: stateById, localById: localById)
                }
            }
            .padding(.bottom, 32)
        }
        .refreshable {
            _ = try? await PodcastService().refresh(podcastId: podcastId)
            if filter == .archive { await loadArchive() }
        }
        .detailTitle(podcast?.title ?? "Podcast")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Podcast Settings", systemImage: "slider.horizontal.3") { showingSettings = true }
                    .disabled(podcast == nil)
            }
        }
        .sheet(isPresented: $showingSettings) {
            if let podcast {
                PodcastSettingsSheet(podcast: podcast, settings: settings, onUnsubscribed: { dismiss() })
            }
        }
        .task(id: filter) {
            if filter == .archive, archive == nil { await loadArchive() }
        }
        .feedback(self)
    }

    private func isPlayed(_ id: String, _ states: [String: MediaState]) -> Bool {
        states[id]?.isFinished == true || states[id]?.isArchived == true
    }

    private func sorted(_ list: [Episode]) -> [Episode] {
        podcast?.overrides.sortOrder == .oldestFirst ? list.reversed() : list
    }

    @ViewBuilder
    private func storedEpisodes(stateById: [String: MediaState], localById: [String: LocalMedia]) -> some View {
        let shown = sorted(filter == .unplayed ? episodes.filter { !isPlayed($0.id, stateById) } : episodes)
        if shown.isEmpty {
            ContentUnavailableView(
                filter == .unplayed ? "All Caught Up" : "No Episodes",
                systemImage: filter == .unplayed ? "checkmark.circle" : "tray",
                description: Text(filter == .unplayed ? "Every episode of this show is played." : "Pull to refresh the feed.")
            )
            .padding(.top, 40)
        } else {
            ForEach(shown) { episode in
                episodeRow(episode, stateById: stateById, localById: localById)
            }
        }
    }

    @ViewBuilder
    private func archiveEpisodes(stateById: [String: MediaState], localById: [String: LocalMedia]) -> some View {
        if let archive {
            let storedById = Dictionary(episodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let items: [ArchiveEpisode] = podcast?.overrides.sortOrder == .oldestFirst ? Array(archive.reversed()) : archive
            ForEach(items) { entry in
                if let stored = storedById[entry.id] {
                    episodeRow(stored, stateById: stateById, localById: localById)
                } else {
                    episodeRow(entry.episode(podcastId: podcastId), stateById: stateById, localById: localById) {
                        await materialize(entry)
                    }
                }
            }
        } else if let archiveError {
            ContentUnavailableView {
                Label("Archive Unavailable", systemImage: "exclamationmark.icloud")
            } description: {
                Text(archiveError)
            } actions: {
                Button("Try Again") { Task { await loadArchive() } }.secondaryPill()
            }
            .padding(.top, 40)
        } else {
            ProgressView("Reading the full feed…")
                .frame(maxWidth: .infinity)
                .padding(.top, 48)
        }
    }

    private func episodeRow(
        _ episode: Episode,
        stateById: [String: MediaState],
        localById: [String: LocalMedia],
        prepare: (@MainActor () async -> Void)? = nil
    ) -> some View {
        let state = stateById[episode.id]
        let local = localById[episode.id]
        let item = PlayableItem.make(episode: episode, podcast: podcast, state: state, local: local, settings: settings)
        return VStack(spacing: 0) {
            actions.row(item: item, publishedAt: episode.publishedAt, state: state, local: local, prepare: prepare)
                .environment(\.openMedia, prepare.map { prepare in
                    OpenMediaAction(tab: openMedia.tab) { item in
                        openMedia(item)
                        Task { await prepare() }
                    }
                } ?? openMedia)
            Divider().padding(.leading, Theme.margin + 64)
        }
    }

    private func header(_ podcast: Podcast, unplayed: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                PodcastArtwork(url: podcast.artworkUrl.flatMap(URL.init(string:)), size: 112)
                VStack(alignment: .leading, spacing: 6) {
                    Text(podcast.title)
                        .font(AppFont.sectionTitle)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(3)
                    if !podcast.author.isEmpty {
                        Text(podcast.author)
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                    }
                    Text(unplayed == 0 ? "All played" : "\(unplayed) unplayed")
                        .font(AppFont.chip)
                        .foregroundStyle(Theme.podcastAccent)
                }
            }
            .accessibilityElement(children: .combine)
            if !podcast.description.isEmpty {
                Text(podcast.description)
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(showsFullDescription ? nil : 3)
                    .onTapGesture { withAnimation(.snappy) { showsFullDescription.toggle() } }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint(showsFullDescription ? "Collapses the description" : "Shows the full description")
            }
        }
        .padding(.horizontal, Theme.margin)
        .padding(.top, 8)
        .feedback("Header", data: podcast.title)
    }

    private func loadArchive() async {
        archiveError = nil
        do {
            archive = try await PodcastService().archive(podcastId: podcastId)
        } catch {
            archiveError = error.localizedDescription
        }
    }

    private func materialize(_ entry: ArchiveEpisode) async {
        do {
            try await PodcastService().materialize(podcastId: podcastId, items: [entry])
        } catch {
            archiveError = error.localizedDescription
        }
    }
}
