import SwiftUI

/// Browse the music exactly as it is laid out in folders.
struct FolderBrowserView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player
    @Environment(PlaylistStore.self) private var playlists
    /// "" = the app's own music folder, "Artist/Album", or "ext:<UUID>/..." inside a linked folder.
    let relativePath: String

    @State private var folders: [String] = []
    /// Linked folders (Mac ~/Music, an SSD...), listed at the top level only.
    @State private var linked: [LinkedRoot] = []
    @State private var files: [Track] = []
    @State private var pendingDelete: String?

    private struct LinkedRoot: Identifiable {
        let id: String  // "ext:<UUID>"
        let name: String
    }

    /// Linked folders are played in place and never deleted by the app.
    private var isLinked: Bool { relativePath.hasPrefix("ext:") }

    private func displayName(_ path: String) -> String {
        ExternalFolderStore.shared.linkedFolderName(forPath: path) ?? (path as NSString).lastPathComponent
    }

    var body: some View {
        List {
            if !files.isEmpty {
                HStack(spacing: 14) {
                    Button { player.play(files) } label: {
                        Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    Button { player.shufflePlay(files) } label: {
                        Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .tint(Theme.accent)
                .listRowSeparator(.hidden)
            }
            ForEach(linked) { root in
                NavigationLink {
                    FolderBrowserView(relativePath: root.id).hidesBarUnderPlayer()
                } label: {
                    Label(root.name, systemImage: "externaldrive.fill")
                        .foregroundStyle(.primary)
                }
                .contextMenu { folderMenu(root.id) }
            }
            ForEach(folders, id: \.self) { name in
                let path = relativePath.isEmpty ? name : relativePath + "/" + name
                NavigationLink {
                    FolderBrowserView(relativePath: path).hidesBarUnderPlayer()
                } label: {
                    Label(name, systemImage: "folder.fill")
                        .foregroundStyle(.primary)
                }
                .swipeActions {
                    if !isLinked {
                        Button(role: .destructive) { pendingDelete = path } label: { Label("Delete", systemImage: "trash") }
                    }
                }
                .contextMenu { folderMenu(path) }
            }
            ForEach(Array(files.enumerated()), id: \.element.id) { index, track in
                TrackRow(track: track, number: track.trackNumber ?? index + 1)
                    .onTapGesture { player.play(files, startAt: index) }
                    .contextMenu { TrackContextMenu(tracks: [track]) }
                    .swipeActions {
                        if !isLinked {
                            Button(role: .destructive) { pendingDelete = track.filePath } label: { Label("Delete", systemImage: "trash") }
                        }
                    }
            }
            if linked.isEmpty && folders.isEmpty && files.isEmpty {
                Text("This folder has no music yet.")
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.plain)
        .navigationTitle(relativePath.isEmpty ? "Folders" : displayName(relativePath))
        .task(id: "\(library.tracks.count)|\(library.isScanning)") { load() }
        .toolbar {
            if !relativePath.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { saveAsPlaylist(relativePath) } label: {
                        Label("Save Folder as Playlist", systemImage: "music.note.list")
                    }
                }
            }
        }
        .confirmationDialog("Delete from this iPhone?", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        ), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let p = pendingDelete { library.delete(relativePath: p) }
                pendingDelete = nil
            }
        } message: {
            Text(deleteMessage)
        }
    }

    @ViewBuilder
    private func folderMenu(_ path: String) -> some View {
        Button { player.play(allTracks(under: path)) } label: { Label("Play Folder", systemImage: "play") }
        Button { player.shufflePlay(allTracks(under: path)) } label: { Label("Shuffle Folder", systemImage: "shuffle") }
        Button { saveAsPlaylist(path) } label: {
            Label("Save Folder as Playlist…", systemImage: "music.note.list")
        }
        TrackContextMenu(tracks: allTracks(under: path))
    }

    private func load() {
        let fm = FileManager.default
        linked = relativePath.isEmpty
            ? ExternalFolderStore.shared.activeRootURLs().map { LinkedRoot(id: "ext:\($0.id.uuidString)", name: $0.name) }
            : []
        let dir: URL
        if isLinked {
            guard let url = ExternalFolderStore.shared.resolveExtPath(relativePath) else {
                folders = []
                files = []
                return
            }
            dir = url
        } else {
            dir = LibraryStore.musicRoot.appendingPathComponent(relativePath, isDirectory: true)
        }
        let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        let exts = LibraryStore.supportedExtensions
        var newFolders: [String] = []
        var newFiles: [Track] = []
        for url in items {
            let name = url.lastPathComponent
            if relativePath.isEmpty && name == "Inbox" { continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            // Library scans don't look inside packages either (for example "Music Library.musiclibrary").
            if values?.isPackage == true { continue }
            if values?.isDirectory == true {
                newFolders.append(name)
            } else if exts.contains(url.pathExtension.lowercased()) {
                let rel = relativePath.isEmpty ? name : relativePath + "/" + name
                if let t = library.track(atRelativePath: rel) {
                    newFiles.append(t)
                } else {
                    // An album file split by a CUE sheet: list its tracks instead.
                    newFiles.append(contentsOf: library.cueTracks(forAudioFile: rel))
                }
            }
        }
        folders = newFolders.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        files = newFiles.sorted {
            if $0.isCueTrack && $1.isCueTrack && $0.filePath != $1.filePath {
                return $0.filePath.localizedStandardCompare($1.filePath) == .orderedAscending
            }
            let a = ($0.discNumber ?? 1, $0.trackNumber ?? Int.max)
            let b = ($1.discNumber ?? 1, $1.trackNumber ?? Int.max)
            if a != b { return a < b }
            return $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending
        }
    }

    /// Warns that a CUE track lives inside one album file, so deleting it deletes every track of that album.
    private var deleteMessage: String {
        guard let path = pendingDelete else { return "" }
        let shared = library.cueTracks(forAudioFile: path).count
        if shared > 1 {
            return "\(path)\n\nThis is one album file split by a CUE sheet. Deleting it removes all \(shared) tracks of the album."
        }
        return path
    }

    /// Every song in the folder and its subfolders, in folder order, named after the folder.
    private func saveAsPlaylist(_ path: String) {
        let tracks = allTracks(under: path)
        guard !tracks.isEmpty else { return }
        playlists.requestNewPlaylist(paths: tracks.map(\.relativePath),
                                     suggestedName: displayName(path))
    }

    private func allTracks(under path: String) -> [Track] {
        let prefix = path + "/"
        return library.tracks
            .filter { $0.relativePath.hasPrefix(prefix) }
            .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }
}
