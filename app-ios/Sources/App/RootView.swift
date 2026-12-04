import Feedback
import SwiftUI

enum AppTab: String, Hashable {
    case listen
    case podcasts
    case audiobooks
    case settings
}

enum ListenRoute: Hashable {
    case playlist(String)
}

/// Details for one episode or book. Every tab's stack can push it, so a tap on a row behaves the same
/// wherever the row is.
enum MediaRoute: Hashable {
    case episode(String)
    case audiobook(String)

    init(_ item: PlayableItem) {
        self = item.mediaKind == .audiobook ? .audiobook(item.id) : .episode(item.id)
    }
}

/// Pushes `MediaRoute` onto the enclosing tab's stack; `RootView` provides one per tab. Equal per tab, so a
/// fresh closure on every `RootView` update doesn't invalidate each row that reads it.
struct OpenMediaAction: Equatable {
    let tab: AppTab?
    let handler: (PlayableItem) -> Void

    func callAsFunction(_ item: PlayableItem) { handler(item) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.tab == rhs.tab }
}

extension EnvironmentValues {
    @Entry var openMedia = OpenMediaAction(tab: nil) { _ in assertionFailure("openMedia is not provided here") }
}

private struct PresentedPDF: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
}

struct RootView: View {
    @Environment(LocalStore.self) private var store
    let session: PlayerSession
    let downloadCenter: DownloadCenter

    @State private var selectedTab: AppTab = .listen
    @State private var listenPath = NavigationPath()
    @State private var podcastsPath = NavigationPath()
    @State private var presentedPDF: PresentedPDF?
    @State private var pdfError: String?
    @Observe(HostNoticeSnapshot.current, async: true) private var hostNoticeSnapshot

    private var podcastActions: PodcastPlaybackActions {
        PodcastPlaybackActions(
            downloadCenter: downloadCenter,
            onPlay: { item in session.play(item: item) },
            onQueueNext: { item in session.addToQueue(item, playNext: true) },
            onDownload: { item in downloadCenter.download(item: item, manual: true, allowCellularOverride: item.allowsCellular) },
            onRemoveDownload: { mediaId in downloadCenter.removeLocalFile(mediaId: mediaId, kind: .episode) },
            activeMediaId: session.activeMediaId,
            isPlaying: session.isPlaying
        )
    }

    var body: some View {
        let hasMiniPlayer = session.currentItem != nil || session.pendingPlayItem != nil || session.finishedPrompt != nil

        TabView(selection: $selectedTab) {
            Tab("Listen", systemImage: "headphones", value: .listen) {
                NavigationStack(path: $listenPath) {
                    ListenTabView(
                        session: session,
                        downloadCenter: downloadCenter,
                        onOpenPlaylist: { playlist in listenPath.append(ListenRoute.playlist(playlist.id)) },
                        onJumpToTab: { tab in selectedTab = tab }
                    ) { item, size in
                        CoverArtworkView(
                            key: item.coverKey ?? item.artworkURL?.absoluteString,
                            downloadCenter: downloadCenter,
                            cornerRadius: size >= 56 ? Theme.smallCornerRadius : Theme.tinyCornerRadius,
                            placeholderSymbol: item.mediaKind == .audiobook ? "book.closed.fill" : "dot.radiowaves.left.and.right",
                            tint: item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent
                        )
                        .frame(width: size, height: size)
                    }
                    .navigationDestination(for: ListenRoute.self) { route in
                        switch route {
                        case .playlist(let playlistId):
                            PlaylistDetailView(playlistId: playlistId, actions: podcastActions)
                        }
                    }
                    .navigationDestination(for: MediaRoute.self, destination: mediaDetail)
                }
                .environment(\.openMedia, OpenMediaAction(tab: .listen) { listenPath.append(MediaRoute($0)) })
            }

            Tab("Podcasts", systemImage: "dot.radiowaves.left.and.right", value: .podcasts) {
                NavigationStack(path: $podcastsPath) {
                    PodcastsTabView(
                        downloadCenter: downloadCenter,
                        onPlay: { item in session.play(item: item) },
                        onQueueNext: { item in session.addToQueue(item, playNext: true) },
                        onDownload: { item in downloadCenter.download(item: item, manual: true, allowCellularOverride: item.allowsCellular) },
                        onRemoveDownload: { mediaId in downloadCenter.removeLocalFile(mediaId: mediaId, kind: .episode) },
                        activeMediaId: session.activeMediaId,
                        isPlaying: session.isPlaying
                    )
                    .navigationDestination(for: MediaRoute.self, destination: mediaDetail)
                }
                .environment(\.openMedia, OpenMediaAction(tab: .podcasts) { podcastsPath.append(MediaRoute($0)) })
            }

            Tab("Audiobooks", systemImage: "book.closed", value: .audiobooks) {
                NavigationStack {
                    AudiobooksTabView(
                        onPlay: { item in session.play(item: item) },
                        onQueueNext: { item in session.addToQueue(item, playNext: true) },
                        downloadCenter: downloadCenter,
                        activeMediaId: session.activeMediaId,
                        isPlaying: session.isPlaying,
                        onPlayFrom: { item, pos in session.play(item: item, startAt: pos) }
                    )
                }
            }

            Tab("Settings", systemImage: "gearshape", value: .settings) {
                NavigationStack {
                    SettingsTabView(session: session, downloadCenter: downloadCenter) {
                        StorageManagerView(downloadCenter: downloadCenter)
                    }
                }
            }
            .badge(hostNoticeSnapshot.evaluate(hostReachable: downloadCenter.hostReachable, lastHostError: downloadCenter.lastHostError).badgeText.map(Text.init))
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory(isEnabled: hasMiniPlayer) {
            MiniPlayerBar(session: session, downloadCenter: downloadCenter)
        }
        .sheet(isPresented: Binding(
            get: { session.isNowPlayingPresented },
            set: { session.isNowPlayingPresented = $0 }
        )) {
            NowPlayingSheet(
                session: session,
                downloadCenter: downloadCenter,
                onOpenPDF: { bookId, pdfKey, title in
                    openCompanionPDF(bookId: bookId, pdfKey: pdfKey, title: title)
                }
            )
        }
        .sheet(item: $presentedPDF) { pdf in
            PDFViewerSheet(url: pdf.url, title: pdf.title)
        }
        .alert(
            "Download Over Cellular?",
            isPresented: Binding(
                get: { session.pendingCellularPrompt != nil },
                set: { if !$0 { session.pendingCellularPrompt = nil } }
            ),
            presenting: session.pendingCellularPrompt
        ) { item in
            Button("Download Once (\(Formatters.bytes(item.audioSizeBytes)))") {
                session.confirmCellularDownloadOnce()
            }
            Button("Always Allow for \(item.mediaKind == .audiobook ? "This Book" : "This Podcast")") {
                session.confirmCellularAlwaysAllow()
            }
            Button("Queue for Wi-Fi") {
                session.queueForWiFiInstead()
            }
            Button("Cancel", role: .cancel) {
                session.pendingCellularPrompt = nil
            }
        } message: { item in
            Text("Cellular downloads are currently off. Download \"\(item.title)\" now over cellular, or queue it for Wi-Fi?")
        }
        .alert(
            "Could Not Open PDF",
            isPresented: Binding(
                get: { pdfError != nil },
                set: { if !$0 { pdfError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { pdfError = nil }
        } message: {
            Text(pdfError ?? "")
        }
        .feedback(self)
    }

    @ViewBuilder
    private func mediaDetail(_ route: MediaRoute) -> some View {
        switch route {
        case .episode(let episodeId):
            EpisodeDetailView(episodeId: episodeId, session: session)
        case .audiobook(let bookId):
            AudiobookDetailView(
                bookId: bookId,
                downloadCenter: downloadCenter,
                activeMediaId: session.activeMediaId,
                isPlaying: session.isPlaying,
                onPlay: { session.play(item: $0) },
                onQueueNext: { session.addToQueue($0, playNext: true) },
                onPlayFrom: { session.play(item: $0, startAt: $1) }
            )
        }
    }

    private func openCompanionPDF(bookId: String, pdfKey: String, title: String) {
        Task {
            do {
                let url = try await downloadCenter.downloadCompanionPDF(bookId: bookId, pdfKey: pdfKey)
                session.isNowPlayingPresented = false
                presentedPDF = PresentedPDF(url: url, title: title)
            } catch {
                pdfError = error.localizedDescription
            }
        }
    }
}
