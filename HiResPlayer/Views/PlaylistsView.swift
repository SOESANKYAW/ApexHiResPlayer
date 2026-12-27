import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Your playlists and the smart lists (Library > Playlists).
struct PlaylistsView: View {
    @Environment(PlaylistStore.self) private var playlists
    @Environment(LibraryStore.self) private var library
    @State private var importing = false
    @State private var message: String?
    @State private var pendingDelete: Playlist?

    var body: some View {
        List {
            Section {
                Button { playlists.requestNewPlaylist() } label: {
                    Label("New Playlist…", systemImage: "plus")
                }
                Button { importing = true } label: {
                    Label("Import Playlist File…", systemImage: "square.and.arrow.down")
                }
            } footer: {
                Text("Import reads M3U and M3U8 files from other players or your Mac. Songs are found by their folder and file names.")
            }

            Section("Smart Lists") {
                ForEach(SmartList.allCases) { kind in
                    NavigationLink {
                        SmartListView(kind: kind).hidesBarUnderPlayer()
                    } label: {
                        Label(kind.title, systemImage: kind.icon)
                    }
                }
            }

            Section("Playlists") {
                if playlists.playlists.isEmpty {
                    Text("No playlists yet. Make one here, or with Add to Playlist in any song or album menu.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                ForEach(playlists.byName) { playlist in
                    NavigationLink {
                        PlaylistDetailView(playlistID: playlist.id).hidesBarUnderPlayer()
                    } label: {
                        PlaylistRow(playlist: playlist)
                    }
                    .swipeActions {
                        Button(role: .destructive) { pendingDelete = playlist } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .navigationTitle("Playlists")
        .fileImporter(isPresented: $importing, allowedContentTypes: M3U.contentTypes, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { importFiles(urls) }
        }
        .confirmationDialog("Delete this playlist?", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        ), titleVisibility: .visible, presenting: pendingDelete) { playlist in
            Button("Delete \"\(playlist.name)\"", role: .destructive) { playlists.delete(playlist.id) }
        } message: { _ in
            Text("The songs stay on your iPhone.")
        }
        .alert(message ?? "", isPresented: Binding(
            get: { message != nil }, set: { if !$0 { message = nil } }
        )) {
            Button("OK", role: .cancel) {}
        }
    }

    private func importFiles(_ urls: [URL]) {
        var notes: [String] = []
        for url in urls {
            guard let result = M3U.importFile(url, library: library) else {
                notes.append("\(url.lastPathComponent) couldn't be read.")
                continue
            }
            guard !result.paths.isEmpty else {
                notes.append("\(url.lastPathComponent) has no songs in it.")
                continue
            }
            playlists.create(name: result.name, paths: result.paths)
            var note = "\"\(result.name)\": \(result.found) of \(result.paths.count) songs found"
            if result.missing > 0 { note += ", the rest are greyed out until their files are on this iPhone" }
            if result.skipped > 0 { note += ". \(result.skipped) web link\(result.skipped == 1 ? "" : "s") skipped" }
            notes.append(note + ".")
        }
        message = notes.joined(separator: "\n")
    }
}

struct PlaylistRow: View {
    @Environment(LibraryStore.self) private var library
    let playlist: Playlist

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(key: artworkKey, size: 50, cornerRadius: 5, title: playlist.name)
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name)
                    .lineLimit(1)
                Text(playlist.entries.count == 1 ? "1 song" : "\(playlist.entries.count) songs")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Cover of the first song that has one.
    private var artworkKey: String? {
        for path in playlist.entries.prefix(25) {
            if let key = library.findTrack(matching: path)?.artworkKey { return key }
        }
        return nil
    }
}

struct PlaylistDetailView: View {
    @Environment(PlaylistStore.self) private var playlists
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player
    @Environment(\.dismiss) private var dismiss
    let playlistID: UUID

    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmDelete = false
    @State private var exportFile: ExportFile?
    @State private var exportError: String?

    var body: some View {
        if let playlist = playlists.playlist(playlistID) {
            content(playlist)
        } else {
            Text("This playlist was deleted.")
                .foregroundStyle(.secondary)
        }
    }

    private struct RowItem: Identifiable {
        let id: String
        let index: Int
        let path: String
        let track: Track?
    }

    private func content(_ playlist: Playlist) -> some View {
        var seen: [String: Int] = [:]
        let rows: [RowItem] = playlist.entries.enumerated().map { index, path in
            let count = seen[path, default: 0]
            seen[path] = count + 1
            return RowItem(id: "\(path)#\(count)", index: index, path: path,
                           track: library.findTrack(matching: path))
        }
        let playable = rows.compactMap(\.track)
        let missing = rows.count - playable.count
        return List {
            Section {
                header(playlist, playable: playable)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            Section {
                ForEach(rows) { row in
                    if let track = row.track {
                        TrackRow(track: track)
                            .onTapGesture {
                                // Missing songs are skipped, so count only the playable ones before this row.
                                let start = rows[..<row.index].compactMap(\.track).count
                                player.play(playable, startAt: start)
                            }
                            .contextMenu { TrackContextMenu(tracks: [track]) }
                    } else {
                        MissingTrackRow(path: row.path)
                    }
                }
                .onDelete { playlists.removeEntries(at: $0, from: playlistID) }
                .onMove { playlists.moveEntries(from: $0, to: $1, in: playlistID) }
            } footer: {
                if missing > 0 {
                    Text(missing == 1
                         ? "1 greyed-out song isn't on this iPhone right now. It comes back when its file is there again."
                         : "\(missing) greyed-out songs aren't on this iPhone right now. They come back when their files are there again.")
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(playlist.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                EditButton()
                Menu {
                    Button {
                        newName = playlist.name
                        renaming = true
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }
                    Button { export(playlist) } label: {
                        Label("Export as M3U8…", systemImage: "square.and.arrow.up")
                    }
                    Button(role: .destructive) { confirmDelete = true } label: {
                        Label("Delete Playlist", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .alert("Rename Playlist", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Save") { playlists.rename(playlistID, to: newName) }
        }
        .confirmationDialog("Delete \"\(playlist.name)\"?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete Playlist", role: .destructive) {
                playlists.delete(playlistID)
                dismiss()
            }
        } message: {
            Text("The songs stay on your iPhone.")
        }
        .sheet(item: $exportFile) { file in
            ShareSheet(items: [file.url])
        }
        .alert(exportError ?? "", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        }
    }

    private func header(_ playlist: Playlist, playable: [Track]) -> some View {
        VStack(spacing: 6) {
            ArtworkView(key: playable.first(where: { $0.artworkKey != nil })?.artworkKey,
                        size: 200, cornerRadius: Theme.cornerLarge, pixels: 700, title: playlist.name)
                .shadow(color: .black.opacity(0.2), radius: 14, y: 6)
                .padding(.bottom, 8)
            Text(playlist.name)
                .font(.title2.bold())
                .multilineTextAlignment(.center)
            Text("\(playable.count == 1 ? "1 song" : "\(playable.count) songs"), \(formatDurationLong(playable.reduce(0) { $0 + $1.duration }))")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 14) {
                Button { player.play(playable) } label: {
                    Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                Button { player.shufflePlay(playable) } label: {
                    Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .tint(Theme.accent)
            .disabled(playable.isEmpty)
            .padding(.top, 10)
        }
        .frame(maxWidth: .infinity)
    }

    private func export(_ playlist: Playlist) {
        do {
            exportFile = ExportFile(url: try M3U.exportFile(playlist, library: library))
        } catch {
            exportError = "Couldn't write the playlist file: \(error.localizedDescription)"
        }
    }
}

/// A playlist entry whose file isn't on the iPhone (deleted, or not imported yet). Kept, greyed out.
struct MissingTrackRow: View {
    let path: String

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.secondary.opacity(0.12))
                .frame(width: 48, height: 48)
                .overlay {
                    Image(systemName: "questionmark")
                        .foregroundStyle(.tertiary)
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .lineLimit(1)
                Text("Not on this iPhone")
                    .font(.subheadline)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .opacity(0.6)
    }

    /// File name without its extension ("album.cue#03" for a CUE track stays as it is).
    private var name: String {
        let file = (path as NSString).lastPathComponent
        return file.contains("#") ? file : (file as NSString).deletingPathExtension
    }
}

struct SmartListView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player
    @Environment(PlaylistStore.self) private var playlists
    let kind: SmartList
    @State private var exportFile: ExportFile?
    @State private var exportError: String?
    @State private var confirmClear = false
    /// Worked out when the library, play counts or favourites change rather than on every redraw.
    @State private var tracks: [Track] = []

    /// Changes whenever something this list depends on changes.
    private var sourceKey: String {
        let stats = PlayStats.shared
        let plays = stats.entries.values.reduce(0) { $0 + $1.count }
        let favourites = FavouritesStore.shared.paths
        return "\(library.tracks.count)|\(library.isScanning)|\(plays)|\(stats.entries.count)|"
            + "\(stats.historyStart.timeIntervalSince1970)|\(favourites.count)|\(favourites.first ?? "")"
    }

    var body: some View {
        List {
            if !tracks.isEmpty {
                HStack(spacing: 14) {
                    Button { player.play(tracks) } label: {
                        Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    Button { player.shufflePlay(tracks) } label: {
                        Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .tint(Theme.accent)
                .listRowSeparator(.hidden)
            }
            Section {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    TrackRow(track: track)
                        .onTapGesture { player.play(tracks, startAt: index) }
                        .contextMenu { TrackContextMenu(tracks: [track]) }
                }
            } footer: {
                Text(kind.footer)
            }
        }
        .listStyle(.plain)
        .task(id: sourceKey) {
            tracks = kind.tracks(in: library, stats: PlayStats.shared)
        }
        .navigationTitle(kind.title)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        playlists.requestNewPlaylist(paths: tracks.map(\.relativePath), suggestedName: kind.title)
                    } label: {
                        Label("Save as Playlist", systemImage: "text.badge.plus")
                    }
                    .disabled(tracks.isEmpty)
                    Button { export(tracks) } label: {
                        Label("Export as M3U8…", systemImage: "square.and.arrow.up")
                    }
                    .disabled(tracks.isEmpty)
                    if kind == .recentlyPlayed {
                        Button(role: .destructive) { confirmClear = true } label: {
                            Label("Clear History", systemImage: "trash")
                        }
                        .disabled(tracks.isEmpty)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog("Clear Recently Played?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) {
                PlayStats.shared.clearHistory()
                ListeningTime.shared.clear()
            }
        } message: {
            Text("This list and your listening time are emptied. Most Played keeps its counts.")
        }
        .sheet(item: $exportFile) { file in
            ShareSheet(items: [file.url])
        }
        .alert(exportError ?? "", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        }
    }

    /// The list as it is now, as an M3U8 file (to keep, or to take to the Mac).
    private func export(_ tracks: [Track]) {
        let snapshot = Playlist(id: UUID(), name: kind.title, created: Date(), entries: tracks.map(\.relativePath))
        do {
            exportFile = ExportFile(url: try M3U.exportFile(snapshot, library: library))
        } catch {
            exportError = "Couldn't write the playlist file: \(error.localizedDescription)"
        }
    }
}

/// Asks for a name when "New Playlist…" was chosen anywhere. Attached to the root view and to Now Playing
/// (which covers the root view); `enabled` keeps the one behind from answering too.
struct NewPlaylistPrompt: ViewModifier {
    @Environment(PlaylistStore.self) private var playlists
    var enabled = true

    @State private var showing = false
    @State private var name = ""
    @State private var paths: [String] = []

    func body(content: Content) -> some View {
        content
            .onChange(of: playlists.newPlaylistRequest) { _, request in
                guard enabled, let request else { return }
                paths = request.paths
                name = request.suggestedName
                playlists.newPlaylistRequest = nil
                showing = true
            }
            .alert("New Playlist", isPresented: $showing) {
                TextField("Playlist name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Create") { playlists.create(name: name, paths: paths) }
            } message: {
                Text(paths.isEmpty
                     ? "Add songs with Add to Playlist in any song or album menu."
                     : (paths.count == 1 ? "1 song will be added." : "\(paths.count) songs will be added."))
            }
    }
}

/// A file to hand to the share sheet.
struct ExportFile: Identifiable {
    let id = UUID()
    let url: URL
}

/// The iOS share sheet: Save to Files, AirDrop to your Mac, and so on.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
