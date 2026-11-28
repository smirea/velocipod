import Feedback
import SwiftUI

/// Creates or edits an Overcast-style Smart Playlist. Podcasts come either from every subscribed show
/// (each one included, prioritized or excluded) or only from the shows picked here.
struct SmartPlaylistEditorSheet: View {
    @Environment(LocalStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Observe(Podcast.subscribed) private var podcasts
    @Observe(Playlist.all) private var playlists

    let original: Playlist?

    @State private var name: String
    @State private var color: String
    @State private var icon: String
    @State private var sortOrder: PlaylistSortOrder
    @State private var rules: PlaylistRules
    @State private var fromSelectedOnly: Bool
    @State private var confirmingDelete = false

    enum Membership: String, CaseIterable, Identifiable {
        case off = "Not Included"
        case included = "Included"
        case priority = "Priority"
        case excluded = "Excluded"

        var id: String { rawValue }
    }

    static let colors = ["orange", "red", "pink", "purple", "indigo", "blue", "teal", "green", "yellow"]
    static let icons = [
        "list.bullet", "star.fill", "bolt.fill", "sun.max.fill", "moon.fill", "car.fill", "figure.run",
        "newspaper.fill", "brain.head.profile", "music.note", "book.closed.fill", "cup.and.saucer.fill",
    ]

    init(playlist: Playlist?) {
        original = playlist
        _name = State(initialValue: playlist?.name ?? "")
        _color = State(initialValue: playlist?.color ?? "blue")
        _icon = State(initialValue: playlist?.icon ?? "list.bullet")
        _sortOrder = State(initialValue: playlist?.sortOrder ?? .newest)
        _rules = State(initialValue: playlist?.rules ?? PlaylistRules())
        _fromSelectedOnly = State(initialValue: !(playlist?.rules.includedPodcastIds.isEmpty ?? true))
    }

    private var isQueue: Bool { original?.kind == .queue }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Playlist Name", text: $name)
                        .font(AppFont.listTitle)
                        .submitLabel(.done)
                        .disabled(isQueue)
                    swatches
                    symbols
                }

                if !isQueue {
                    Section("Episodes") {
                        Picker("Sort", selection: $sortOrder) {
                            ForEach(PlaylistSortOrder.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        Toggle("Unplayed Only", isOn: $rules.unplayedOnly)
                        Toggle("Downloaded Only", isOn: $rules.downloadedOnly)
                        Toggle("Include Audiobooks", isOn: $rules.includeAudiobooks)
                    }

                    Section {
                        Picker("Podcasts", selection: $fromSelectedOnly) {
                            Text("All Podcasts").tag(false)
                            Text("Selected Podcasts").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .listRowSeparator(.hidden)
                        ForEach(podcasts) { podcast in
                            membershipRow(podcast)
                        }
                    } header: {
                        Text("Podcasts")
                    } footer: {
                        Text("Priority podcasts always play first, in the order you marked them.")
                    }

                    if let original {
                        Section {
                            Button("Delete Playlist", role: .destructive) { confirmingDelete = true }
                        }
                        .alert("Delete \(original.name)?", isPresented: $confirmingDelete) {
                            Button("Delete", role: .destructive) {
                                store.delete(Playlist.self, id: original.id)
                                dismiss()
                            }
                            Button("Cancel", role: .cancel) {}
                        }
                    }
                } else {
                    Section {
                        Picker("Show", selection: $rules.unplayedOnly) {
                            Text("Unplayed Items").tag(true)
                            Text("Everything Queued").tag(false)
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .detailTitle(original == nil ? "New Smart Playlist" : "Edit Playlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") { save() }
                        .disabled(trimmedName.isEmpty)
                }
            }
        }
        .feedback(self)
    }

    private var swatches: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(Self.colors, id: \.self) { name in
                    Button {
                        color = name
                    } label: {
                        Circle()
                            .fill(Theme.playlistColor(name))
                            .frame(width: 30, height: 30)
                            .overlay {
                                if color == name {
                                    Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(Theme.onAccent)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(name.capitalized)
                    .accessibilityAddTraits(color == name ? .isSelected : [])
                }
            }
            .padding(.vertical, 4)
        }
        .feedback("Colors", data: color)
    }

    private var symbols: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
            ForEach(Self.icons, id: \.self) { symbol in
                Button {
                    icon = symbol
                } label: {
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(icon == symbol ? Theme.onAccent : Theme.textSecondary)
                        .frame(width: 40, height: 40)
                        .background(icon == symbol ? Theme.playlistColor(color) : Theme.surfaceRaised, in: .rect(cornerRadius: Theme.tinyCornerRadius))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(symbol.replacingOccurrences(of: ".fill", with: "").replacingOccurrences(of: ".", with: " "))
                .accessibilityAddTraits(icon == symbol ? .isSelected : [])
            }
        }
        .padding(.vertical, 4)
        .feedback("Icons", data: icon)
    }

    private func membershipRow(_ podcast: Podcast) -> some View {
        let options: [Membership] = fromSelectedOnly ? [.off, .included, .priority] : [.included, .priority, .excluded]
        return Picker(selection: Binding(get: { membership(of: podcast.id) }, set: { setMembership($0, for: podcast.id) })) {
            ForEach(options) { Text($0.rawValue).tag($0) }
        } label: {
            HStack(spacing: 10) {
                PodcastArtwork(url: podcast.artworkUrl.flatMap(URL.init(string:)), size: 32)
                Text(podcast.title).lineLimit(1)
            }
        }
        .pickerStyle(.menu)
    }

    private func membership(of id: String) -> Membership {
        if rules.priorityPodcastIds.contains(id) { return .priority }
        if fromSelectedOnly { return rules.includedPodcastIds.contains(id) ? .included : .off }
        return rules.excludedPodcastIds.contains(id) ? .excluded : .included
    }

    private func setMembership(_ value: Membership, for id: String) {
        rules.priorityPodcastIds.removeAll { $0 == id }
        rules.includedPodcastIds.removeAll { $0 == id }
        rules.excludedPodcastIds.removeAll { $0 == id }
        switch value {
        case .off: break
        case .included: if fromSelectedOnly { rules.includedPodcastIds.append(id) }
        case .priority:
            rules.priorityPodcastIds.append(id)
            if fromSelectedOnly { rules.includedPodcastIds.append(id) }
        case .excluded: rules.excludedPodcastIds.append(id)
        }
    }

    private func save() {
        var saved = rules
        if fromSelectedOnly {
            saved.excludedPodcastIds = []
            var seen = Set<String>()
            saved.includedPodcastIds = (saved.includedPodcastIds + saved.priorityPodcastIds).filter { seen.insert($0).inserted }
        } else {
            saved.includedPodcastIds = []
        }
        let rules = saved
        let name = trimmedName
        let color = color
        let icon = icon
        let sortOrder = sortOrder
        if let original {
            store.edit(Playlist.self, id: original.id) { playlist in
                playlist.name = name
                playlist.color = color
                playlist.icon = icon
                if playlist.kind == .smart { playlist.sortOrder = sortOrder }
                playlist.rules = rules
            }
        } else {
            store.insert(Playlist(
                name: name,
                kind: .smart,
                color: color,
                icon: icon,
                sortOrder: sortOrder,
                position: (playlists.map(\.position).max() ?? 0) + 1,
                rules: rules
            ))
        }
        dismiss()
    }
}
