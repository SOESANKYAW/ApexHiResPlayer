import SwiftUI

/// Library > Genres: every genre in your tags, with how many songs each has.
struct GenresView: View {
    @Environment(LibraryStore.self) private var library
    @State private var query = ""
    /// Grouped when the library changes rather than on every redraw.
    @State private var all: [Genre] = []
    @State private var loaded = false

    struct Genre: Identifiable, Hashable {
        var id: String { key }
        let key: String
        let name: String
        let tracks: [Track]
    }

    var body: some View {
        let genres = filtered(all)
        List {
            ForEach(genres) { genre in
                NavigationLink {
                    GenreDetailView(genre: genre).hidesBarUnderPlayer()
                } label: {
                    HStack(spacing: 12) {
                        ArtworkView(key: genre.tracks.first(where: { $0.artworkKey != nil })?.artworkKey,
                                    size: 50, cornerRadius: 5, title: genre.name)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(genre.name).lineLimit(1)
                            Text(genre.tracks.count == 1 ? "1 song" : "\(genre.tracks.count) songs")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if loaded && genres.isEmpty {
                Text(query.isEmpty ? "No genre tags in your music yet." : "No genre matches.")
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.plain)
        .task(id: "\(library.tracks.count)|\(library.isScanning)") {
            all = GenresView.genres(in: library.tracks)
            loaded = true
        }
        .navigationTitle("Genres")
        .searchable(text: $query, prompt: "Find in Genres")
    }

    private func filtered(_ list: [Genre]) -> [Genre] {
        guard !query.isEmpty else { return list }
        return list.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    /// Groups songs by genre, ignoring letter case ("Rock" and "rock" are one genre). A tag holding several
    /// genres separated by ";" (as some taggers write them) puts the song in each.
    static func genres(in tracks: [Track]) -> [Genre] {
        var names: [String: String] = [:]
        var byKey: [String: [Track]] = [:]
        for track in tracks {
            guard let tag = track.genre else { continue }
            for part in tag.split(separator: ";") {
                let name = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let key = name.lowercased()
                if names[key] == nil { names[key] = name }
                byKey[key, default: []].append(track)
            }
        }
        return byKey.map { key, list in Genre(key: key, name: names[key] ?? key, tracks: list) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct GenreDetailView: View {
    @Environment(PlayerController.self) private var player
    @Environment(LibraryStore.self) private var library
    let genre: GenresView.Genre

    /// By artist, then album, then disc and track number. The library's current copies, so new covers show.
    private var songs: [Track] {
        genre.tracks.map { library.track(atRelativePath: $0.relativePath) ?? $0 }.sorted { a, b in
            if a.displayAlbumArtist != b.displayAlbumArtist {
                return a.displayAlbumArtist.localizedStandardCompare(b.displayAlbumArtist) == .orderedAscending
            }
            if a.displayAlbum != b.displayAlbum {
                return a.displayAlbum.localizedStandardCompare(b.displayAlbum) == .orderedAscending
            }
            return (a.discNumber ?? 1, a.trackNumber ?? Int.max) < (b.discNumber ?? 1, b.trackNumber ?? Int.max)
        }
    }

    var body: some View {
        let list = songs
        List {
            HStack(spacing: 14) {
                Button { player.play(list) } label: {
                    Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                Button { player.shufflePlay(list) } label: {
                    Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.bordered)
            .tint(Theme.accent)
            .listRowSeparator(.hidden)
            ForEach(Array(list.enumerated()), id: \.element.id) { index, track in
                TrackRow(track: track)
                    .onTapGesture { player.play(list, startAt: index) }
                    .contextMenu { TrackContextMenu(tracks: [track]) }
            }
        }
        .listStyle(.plain)
        .navigationTitle(genre.name)
    }
}
