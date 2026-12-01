import Feedback
import SwiftUI
import UniformTypeIdentifiers

/// Add a show by Apple Podcasts search or a pasted feed URL, or import an Overcast `.opml` export.
struct AddPodcastSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Observe(Podcast.subscribed) private var subscribed

    @State private var query = ""
    @State private var results: [PodcastSearchResult] = []
    @State private var searching = false
    @State private var searchError: String?
    @State private var feedUrl = ""
    @State private var adding: Set<String> = []
    @State private var added: Set<String> = []
    @State private var importing = false
    @State private var importStatus: String?
    @State private var importRunning = false
    @State private var error: String?
    @State private var path: [PodcastSearchResult] = []

    private let service = PodcastService()
    private static let opmlTypes: [UTType] = [UTType(filenameExtension: "opml"), .xml].compactMap(\.self)

    var body: some View {
        let subscribedFeeds = Set(subscribed.map(\.feedUrl))

        NavigationStack(path: $path) {
            List {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    feedUrlSection
                    importSection
                } else {
                    searchSection(subscribedFeeds: subscribedFeeds)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Apple Podcasts")
            .autocorrectionDisabled()
            .task(id: query) { await search() }
            .detailTitle("Add Podcast")
            .navigationDestination(for: PodcastSearchResult.self) { result in
                PodcastPreviewView(
                    result: result,
                    state: subscribeState(result, subscribedFeeds: subscribedFeeds),
                    onSubscribe: { Task { await subscribe(result) } }
                )
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: Self.opmlTypes) { result in
                switch result {
                case .success(let url): Task { await importOPML(from: url) }
                case .failure(let failure): error = failure.localizedDescription
                }
            }
            .alert("Couldn't Add Podcast", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
        }
        .feedback(self)
    }

    private var feedUrlSection: some View {
        Section {
            HStack {
                TextField("https://example.com/feed.xml", text: $feedUrl)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit { Task { await subscribe(feedUrl) } }
                    .accessibilityLabel("Feed URL")
                if adding.contains(feedUrl) {
                    ProgressView()
                } else {
                    Button("Add") { Task { await subscribe(feedUrl) } }
                        .chipButton()
                        .disabled(URL(string: feedUrl.trimmingCharacters(in: .whitespaces))?.host == nil)
                }
            }
            if UIPasteboard.general.hasURLs, feedUrl.isEmpty {
                Button("Paste Feed URL", systemImage: "doc.on.clipboard") {
                    feedUrl = UIPasteboard.general.url?.absoluteString ?? ""
                }
            }
        } header: {
            Text("RSS Feed URL")
        } footer: {
            Text("Any RSS or Atom podcast feed, including private and premium feeds.")
        }
    }

    private var importSection: some View {
        Section {
            Button {
                importing = true
            } label: {
                Label(importRunning ? "Importing…" : "Import OPML File", systemImage: "square.and.arrow.down")
            }
            .disabled(importRunning)
            if let importStatus {
                Text(importStatus)
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.textSecondary)
            }
        } header: {
            Text("Import")
        } footer: {
            Text("Overcast's extended OPML export also brings played episodes, progress, and playlists.")
        }
    }

    @ViewBuilder
    private func searchSection(subscribedFeeds: Set<String>) -> some View {
        if searching, results.isEmpty {
            ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
        } else if let searchError {
            Text(searchError).foregroundStyle(Theme.textSecondary)
        } else if results.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            ForEach(results) { result in
                SearchResultRow(
                    result: result,
                    state: subscribeState(result, subscribedFeeds: subscribedFeeds),
                    onOpen: { path.append(result) },
                    onSubscribe: { Task { await subscribe(result) } }
                )
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            }
        }
    }

    private func subscribeState(_ result: PodcastSearchResult, subscribedFeeds: Set<String>) -> SearchResultRow.SubscribeState {
        if subscribedFeeds.contains(result.feedUrl) || added.contains(result.feedUrl) { return .subscribed }
        return adding.contains(result.feedUrl) ? .adding : .available
    }

    /// The one subscribe from search, row and preview alike: it carries the Apple artwork for feeds without their own.
    private func subscribe(_ result: PodcastSearchResult) async {
        await subscribe(result.feedUrl, artworkUrl: result.artworkUrl)
    }

    private func search() async {
        let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else {
            results = []
            return
        }
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        searching = true
        defer { searching = false }
        do {
            results = try await service.search(term)
            searchError = nil
        } catch is CancellationError {
        } catch {
            searchError = error.localizedDescription
        }
    }

    private func subscribe(_ raw: String, artworkUrl: String? = nil) async {
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, !adding.contains(url) else { return }
        adding.insert(url)
        defer { adding.remove(url) }
        do {
            try await service.subscribe(feedUrl: url, artworkUrl: artworkUrl)
            added.insert(url)
            if url == feedUrl { feedUrl = "" }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func importOPML(from url: URL) async {
        importRunning = true
        defer { importRunning = false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let xml = try String(contentsOf: url, encoding: .utf8)
            let summary = try await service.importOPML(xml)
            importStatus = "\(summary.podcasts) shows, \(summary.subscribed) new, \(summary.seededPlaylists) playlists. Fetching feeds…"
            var pending = summary.pending
            while pending > 0 {
                let next = try await service.refresh().pending
                if next >= pending { break }
                pending = next
                importStatus = "\(summary.podcasts) shows imported. \(pending) feeds left to fetch…"
            }
            importStatus = pending == 0
                ? "Imported \(summary.podcasts) shows and \(summary.seededPlaylists) playlists."
                : "Imported \(summary.podcasts) shows. \(pending) feeds will finish in the background."
        } catch {
            importStatus = nil
            self.error = error.localizedDescription
        }
    }
}

struct SearchResultRow: View {
    enum SubscribeState { case available, adding, subscribed }

    let result: PodcastSearchResult
    let state: SubscribeState
    let onOpen: () -> Void
    let onSubscribe: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    PodcastArtwork(url: result.artworkUrl.flatMap(URL.init(string:)), size: 52)
                    info
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the podcast and its episodes")
            Group {
                switch state {
                case .available:
                    Button(action: onSubscribe) {
                        Image(systemName: "plus")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(Theme.podcastAccent)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Subscribe to \(result.title)")
                case .adding:
                    ProgressView()
                case .subscribed:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(Theme.success)
                        .accessibilityLabel("Subscribed")
                }
            }
            .frame(width: 52, height: 52)
        }
        .feedback(self)
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(result.title)
                .font(AppFont.rowTitle)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
            Text(result.author)
                .font(AppFont.rowDetail)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
            if let genre = result.genres.first {
                Text(genre)
                    .font(AppFont.badge)
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
