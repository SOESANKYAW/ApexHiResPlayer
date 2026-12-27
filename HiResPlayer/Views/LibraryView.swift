import SwiftUI
import UIKit
import UniformTypeIdentifiers

@Observable
final class ImportController {
    var isImporting = false
    var message = ""
    var lastResult: String?

    func run(_ urls: [URL], library: LibraryStore) {
        guard !urls.isEmpty else { return }
        isImporting = true
        message = "Preparing…"
        Task.detached(priority: .userInitiated) { [self] in
            let result = Importer.importItems(urls) { done, total, name in
                DispatchQueue.main.async { self.message = "\(done + 1) of \(max(total, done + 1)): \(name)" }
            }
            await MainActor.run {
                self.isImporting = false
                var text = "Imported \(result.copied) file\(result.copied == 1 ? "" : "s")"
                if result.extras > 0 { text += ", \(result.extras) lyrics or cover file\(result.extras == 1 ? "" : "s")" }
                if result.skipped > 0 { text += ", \(result.skipped) already there" }
                if result.unsupported > 0 { text += ", \(result.unsupported) not supported" }
                if !result.failed.isEmpty { text += ", \(result.failed.count) failed" }
                self.lastResult = text
                library.rescan()
            }
        }
    }
}

private enum LibraryImportAction {
    case linkFolderInPlace
    case copyFiles
    case copyFolder

    var allowedTypes: [UTType] {
        switch self {
        case .linkFolderInPlace, .copyFolder:
            return [.folder]
        case .copyFiles:
            return [.audio, .data, .item]
        }
    }
}

struct LibraryView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(ImportController.self) private var importer
    @State private var activeImportAction: LibraryImportAction = .linkFolderInPlace
    @State private var showFileImporter = false
    @State private var isDropTargeted = false
    @State private var recentAlbums: [Album] = []
    @State private var showWiFi = false
    @Environment(\.tabBarPlacement) private var tabBarPlacement

    /// The sidebar already lists Artists, Albums and so on, so the rows would only repeat it.
    private var sidebarListsSections: Bool { tabBarPlacement == .sidebar }

    private func presentImporter(_ action: LibraryImportAction) {
        activeImportAction = action
        // Let Menu dismissal finish cleanly before UIKitMacHelper opens NSOpenPanel.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            showFileImporter = true
        }
    }

    // Two columns on a portrait iPhone, four or five when it is turned sideways.
    private let columns = [GridItem(.adaptive(minimum: 155), spacing: 16)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if SigningExpiry.isSoon, let days = SigningExpiry.daysLeft {
                    // Free Apple ID installs stop opening after 7 days: warn before that happens.
                    Label(days == 0 ? "Apex Hi-Res Player stops opening today. Renew it from your Mac (Cmd+R in Xcode)."
                          : "Apex Hi-Res Player stops opening in \(days) day\(days == 1 ? "" : "s"). Renew it from your Mac (Cmd+R in Xcode).",
                          systemImage: "clock.badge.exclamationmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 20)
                        .padding(.bottom, 12)
                }
                if !sidebarListsSections {
                    VStack(spacing: 0) {
                        navRow("Favourites", icon: "heart", .favourites)
                        Divider().padding(.leading, 44)
                        navRow("Playlists", icon: "music.note.list", .playlists)
                        Divider().padding(.leading, 44)
                        navRow("Artists", icon: "music.microphone", .artists)
                        Divider().padding(.leading, 44)
                        navRow("Albums", icon: "square.stack", .albums)
                        Divider().padding(.leading, 44)
                        navRow("Songs", icon: "music.note", .songs)
                        Divider().padding(.leading, 44)
                        navRow("Genres", icon: "guitars", .genres)
                        Divider().padding(.leading, 44)
                        navRow("Hi-Res & DSD", icon: "waveform", .hiRes)
                        Divider().padding(.leading, 44)
                        navRow("Folders", icon: "folder", .folders)
                    }
                    .padding(.horizontal, 20)
                }

                if importer.isImporting || library.isScanning {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(importer.isImporting ? importer.message :
                                "Reading tags… \(library.scanProgress.done) of \(library.scanProgress.total)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                }

                if library.tracks.isEmpty && !library.isScanning {
                    emptyState
                } else {
                    if !sidebarListsSections {
                        Text("Recently Added")
                            .font(.title2.bold())
                            .padding(.horizontal, 20)
                            .padding(.top, 20)
                            .padding(.bottom, 10)
                    }
                    LazyVGrid(columns: columns, spacing: 20) {
                        ForEach(recentAlbums) { album in
                            NavigationLink(value: album) { AlbumTile(album: album) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            .padding(.bottom, 92)
        }
        .navigationTitle(sidebarListsSections ? "Recently Added" : "Library")
        .musicDestinations()
        .navigationDestination(for: LibraryRoute.self) { $0.screen.hidesBarUnderPlayer() }
        .toolbar {
            if CompanionSyncService.isReceiverDevice, let remote = CompanionSyncService.shared.remoteSnapshot {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        CompanionSyncService.shared.requestExpandMirror()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: remote.isDirectHiResStream ? "bolt.horizontal.fill" : "iphone.radiowaves.left.and.right")
                                .foregroundStyle(remote.isDirectHiResStream ? Color.green : Theme.accent)
                            Text(remote.isDirectHiResStream ? "Hi-Res Direct" : "iPhone Playing")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .accessibilityLabel("Open Full-Window iPhone Mirror")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    #if targetEnvironment(macCatalyst)
                    Button {
                        if ExternalFolderStore.shared.linkMacUserMusicFolder() {
                            library.rescan()
                        }
                    } label: {
                        Label("Link ~/Music Folder In-Place", systemImage: "music.note.house")
                    }
                    #endif
                    Button { presentImporter(.linkFolderInPlace) } label: { Label("Link Folder In-Place (No Copy)…", systemImage: "folder.badge.gearshape") }
                    Button { presentImporter(.copyFiles) } label: { Label("Import Files (Copy)…", systemImage: "doc.badge.plus") }
                    Button { presentImporter(.copyFolder) } label: { Label("Import Folder (Copy)…", systemImage: "folder.badge.plus") }
                    Button { showWiFi = true } label: { Label("Wi-Fi Transfer…", systemImage: "wifi") }
                    Divider()
                    Button { library.rescan() } label: { Label("Rescan Library", systemImage: "arrow.clockwise") }
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .symbolRenderingMode(.hierarchical)
                        .font(.title3)
                        .frame(width: 44, height: 44)
                }
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: activeImportAction.allowedTypes,
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                switch activeImportAction {
                case .linkFolderInPlace:
                    for u in urls { _ = ExternalFolderStore.shared.addFolder(u) }
                    library.rescan()
                case .copyFiles, .copyFolder:
                    importer.run(urls, library: library)
                }
            case .failure(let error):
                StorageHealthMonitor.shared.lastWriteError = "Folder/file picker couldn't open: \(error.localizedDescription)"
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedURLs(providers)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Theme.accent, lineWidth: 3)
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .refreshable { library.rescan() }
        .sheet(isPresented: $showWiFi) {
            WiFiTransferView()
                .environment(library)
        }
        .task(id: "\(library.albums.count)|\(library.tracks.count)|\(library.isScanning)") {
            recentAlbums = newestAlbums()
        }
        .alert(importer.lastResult ?? "", isPresented: Binding(
            get: { importer.lastResult != nil },
            set: { if !$0 { importer.lastResult = nil } }
        )) {
            Button("OK", role: .cancel) {}
        }
    }

    /// Newest 20 albums, sorted when the library changes rather than on every redraw.
    private func newestAlbums() -> [Album] {
        let dated = library.albums.map { ($0, $0.tracks.map(\.modified).max() ?? .distantPast) }
        return Array(dated.sorted { $0.1 > $1.1 }.prefix(20).map(\.0))
    }

    private func navRow(_ title: String, icon: String, _ route: LibraryRoute) -> some View {
        NavigationLink(value: route) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                    .frame(width: 30)
                Text(title)
                    .font(.title3)
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .macFlatControls()
    }

    private func handleDroppedURLs(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let resolved: URL?
                if let data = item as? Data {
                    resolved = URL(dataRepresentation: data, relativeTo: nil)
                } else if let url = item as? URL {
                    resolved = url
                } else {
                    resolved = nil
                }
                guard let url = resolved else { return }
                Task { @MainActor in
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                        _ = ExternalFolderStore.shared.addFolder(url)
                        library.rescan()
                    } else {
                        importer.run([url], library: library)
                    }
                }
            }
        }
        return true
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "music.note.house")
                .font(.system(size: 32))
                .foregroundStyle(Theme.accent)
            Text("Add your music")
                .font(.title3.bold())
            Text("Link an existing folder in place (or drag a folder here on Mac), import files, or generate lossless Hi-Res test tones.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button { presentImporter(.linkFolderInPlace) } label: { Label("Link Folder", systemImage: "folder.badge.gearshape") }
                Button { presentImporter(.copyFiles) } label: { Label("Import Files", systemImage: "doc.badge.plus") }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .padding(.top, 2)
            #if targetEnvironment(macCatalyst)
            Button {
                if ExternalFolderStore.shared.linkMacUserMusicFolder() {
                    library.rescan()
                }
            } label: {
                Label("Link ~/Music Folder Now", systemImage: "folder")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            #endif
            Button {
                Task.detached(priority: .userInitiated) {
                    _ = try? TestTones.generate()
                    await MainActor.run { library.rescan() }
                }
            } label: {
                Label("Create Sample Hi-Res Test Tones", systemImage: "waveform")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity)
    }
}

struct AlbumTile: View {
    let album: Album

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ArtworkView(key: album.artworkKey, cornerRadius: Theme.cornerSmall, pixels: 600, title: album.title)
            Text(album.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .padding(.top, 2)
            Text(album.artist)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

struct AlbumsView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.verticalSizeClass) private var heightClass
    @State private var query = ""
    /// The album at the top of the grid, and the one in the middle of Cover Flow: turning the iPhone keeps the place.
    @State private var place: Album.ID?
    // Two columns on a portrait iPhone, four or five when it is turned sideways.
    private let columns = [GridItem(.adaptive(minimum: 155), spacing: 16)]

    var body: some View {
        let albums = filtered
        Group {
            if CoverFlow.isOn(idiom: UIDevice.current.userInterfaceIdiom, heightClass: heightClass) && !albums.isEmpty {
                CoverFlowView(albums: albums, centered: $place)
            } else {
                grid(albums)
            }
        }
        .navigationTitle("Albums")
        .searchable(text: $query, prompt: "Find in Albums")
    }

    private func grid(_ albums: [Album]) -> some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(albums) { album in
                    NavigationLink(value: album) { AlbumTile(album: album) }
                        .buttonStyle(.plain)
                        .contextMenu { TrackContextMenu(tracks: album.tracks) }
                }
            }
            .scrollTargetLayout()
            .padding(20)
        }
        .scrollPosition(id: $place, anchor: .top)
    }

    private var filtered: [Album] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return library.albums }
        let folded = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return library.albums.filter { $0.searchKey.contains(folded) }
    }
}

/// iPhone turned sideways in Albums: covers in a row, the middle one facing you, the others turned away, each with a
/// reflection. Follows Allow Landscape (the app only turns when it may). Reduce Motion gets a flat row.
enum CoverFlow {
    static func isOn(idiom: UIUserInterfaceIdiom, heightClass: UserInterfaceSizeClass?) -> Bool {
        idiom == .phone && heightClass == .compact
    }

    /// Covers stand this far apart, in cover widths, so the turned covers stack and overlap.
    static let step: CGFloat = 0.42

    /// How a cover sits, from how far it is from the middle (`offset`: 0 in the middle, 1 one step away).
    /// `shift` (in cover widths) moves the covers beside the middle one outwards, so it stays clear.
    static func tilt(offset: CGFloat, reduceMotion: Bool) -> (degrees: Double, scale: CGFloat, shift: CGFloat) {
        guard offset.isFinite else { return (0, 1, 0) }
        let o = min(max(offset, -1), 1)
        if reduceMotion { return (0, 1 - 0.12 * abs(o), 0) }
        return (Double(-o) * 55, 1 - 0.18 * abs(o), o * 0.5)
    }
}

struct CoverFlowView: View {
    let albums: [Album]
    @Binding var centered: Album.ID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            // The cover and its reflection (1.32 covers tall) take the height left after the names, so nothing
            // is pushed under the navigation bar when the bars leave little room.
            let side = max(60, min((geo.size.height - 64) / 1.32, geo.size.width * 0.36))
            let centreIndex = albums.firstIndex { $0.id == (centered ?? albums.first?.id) } ?? 0
            let current = albums.indices.contains(centreIndex) ? albums[centreIndex] : nil
            // A flat row with gaps when Reduce Motion is on; otherwise packed so the turned covers overlap.
            let pitch = reduceMotion ? side + 16 : side * CoverFlow.step
            VStack(spacing: 6) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: pitch - side) {
                            ForEach(Array(albums.enumerated()), id: \.element.id) { index, album in
                                cover(album, side: side, pitch: pitch, isCentre: index == centreIndex)
                                    .zIndex(-Double(abs(index - centreIndex)))  // nearer the middle sits on top
                                    .id(album.id)
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .contentMargins(.horizontal, max(0, (geo.size.width - side) / 2), for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned)
                    .scrollPosition(id: $centered, anchor: .center)
                    .frame(height: side * 1.32)
                    .onAppear {
                        if let id = centered ?? albums.first?.id { proxy.scrollTo(id, anchor: .center) }
                    }
                }
                VStack(spacing: 2) {
                    Text(current?.title ?? "")
                        .font(.headline)
                    Text(current?.artist ?? "")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .padding(.horizontal, 40)
                .accessibilityHidden(true)  // each cover already reads its album and artist
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()  // the stacked covers stop at the safe area, clear of the Dynamic Island
        }
        .sensoryFeedback(.impact(weight: .light), trigger: centered) { old, new in old != nil && new != nil && old != new }
    }

    @ViewBuilder
    private func cover(_ album: Album, side: CGFloat, pitch: CGFloat, isCentre: Bool) -> some View {
        let flat = reduceMotion
        let face = VStack(spacing: 3) {
            ArtworkView(key: album.artworkKey, size: side, cornerRadius: 4, pixels: 420, title: album.title)
            // The reflection: the same cover upside down, fading into the floor.
            ArtworkView(key: album.artworkKey, size: side, cornerRadius: 4, pixels: 420, title: album.title)
                .scaleEffect(x: 1, y: -1)
                .frame(height: side * 0.28, alignment: .bottom)
                .clipped()
                .mask(LinearGradient(colors: [.black.opacity(0.35), .clear], startPoint: .top, endPoint: .bottom))
                .accessibilityHidden(true)
        }
        .frame(width: side)
        .visualEffect { content, proxy in
            // How far this cover sits from the middle of what the scroll view shows, in steps.
            // Measured against the scroll view's own visible bounds, so its insets can't shift the middle.
            let visible = proxy.bounds(of: .scrollView(axis: .horizontal)) ?? .zero
            let offset = (proxy.size.width / 2 - visible.midX) / pitch
            let t = CoverFlow.tilt(offset: offset, reduceMotion: flat)
            return content
                .rotation3DEffect(.degrees(t.degrees), axis: (x: 0, y: 1, z: 0), perspective: 0.6)
                .scaleEffect(t.scale)
                .offset(x: t.shift * side)
        }
        Group {
            if isCentre {
                NavigationLink(value: album) { face }
            } else {
                Button { withAnimation(.snappy) { centered = album.id } } label: { face }
            }
        }
        .buttonStyle(.plain)
        .contextMenu { TrackContextMenu(tracks: album.tracks) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(album.title), \(album.artist)")
        .accessibilityHint(isCentre ? "Opens the album" : "Moves this album to the middle")
        .accessibilityAddTraits(.isButton)
    }
}

struct AlbumDetailView: View {
    @Environment(PlayerController.self) private var player
    @Environment(LibraryStore.self) private var library
    /// The album as it was opened. `album` below is the library's current copy (a cover added here shows at once).
    let opened: Album

    init(album: Album) { opened = album }

    private var album: Album { library.albums.first { $0.id == opened.id } ?? opened }

    private var discs: [Int: [Track]] { Dictionary(grouping: album.tracks) { $0.discNumber ?? 1 } }

    var body: some View {
        List {
            Section {
                VStack(spacing: 6) {
                    ArtworkView(key: album.artworkKey, size: 250, cornerRadius: Theme.cornerLarge, pixels: 900, title: album.title)
                        .shadow(color: .black.opacity(0.2), radius: 14, y: 6)
                        .padding(.bottom, 10)
                    Text(album.title)
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                    Text(album.artist)
                        .font(.title3)
                        .foregroundStyle(Theme.accent)
                        .multilineTextAlignment(.center)
                    Text([album.genre, album.year].compactMap { $0 }.joined(separator: " · "))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                    QualityBadge(label: album.qualityLabel)
                        .padding(.top, 2)
                    HStack(spacing: 14) {
                        Button { player.play(album.tracks) } label: {
                            Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                        }
                        Button { player.shufflePlay(album.tracks) } label: {
                            Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .tint(Theme.accent)
                    .padding(.top, 12)
                }
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }

            ForEach(discs.keys.sorted(), id: \.self) { disc in
                Section(discs.count > 1 ? "Disc \(disc)" : "") {
                    ForEach(discs[disc] ?? []) { track in
                        TrackRow(track: track, number: track.trackNumber ?? ((album.tracks.firstIndex(of: track) ?? 0) + 1))
                            .onTapGesture {
                                if let i = album.tracks.firstIndex(of: track) { player.play(album.tracks, startAt: i) }
                            }
                            .contextMenu { TrackContextMenu(tracks: [track]) }
                    }
                }
            }

            Section {
                Text("\(album.tracks.count) songs, \(formatDurationLong(album.duration))\n\(album.formatSummary)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ArtistsView: View {
    @Environment(LibraryStore.self) private var library
    @State private var query = ""
    /// The A–Z strip's letters, worked out when the library changes rather than on every redraw.
    @State private var index: [(key: String, id: String)] = []

    var body: some View {
        let artists = filtered
        ScrollViewReader { proxy in
            List(artists) { artist in
                NavigationLink(value: artist) {
                    HStack(spacing: 12) {
                        ArtworkView(key: artist.artworkKey, size: 50, cornerRadius: 25, title: artist.name)
                        Text(artist.name)
                    }
                }
                .id(artist.id)
            }
            .listStyle(.plain)
            .overlay(alignment: .trailing) {
                if query.isEmpty && artists.count > IndexLetter.minimumItems && !index.isEmpty {
                    AlphabetIndexBar(keys: index.map(\.key)) { key in
                        if let target = index.first(where: { $0.key == key }) {
                            proxy.scrollTo(target.id, anchor: .top)
                        }
                    }
                    .padding(.trailing, 2)
                }
            }
        }
        .task(id: "\(library.artists.count)|\(library.isScanning)") {
            index = IndexLetter.firstIDs(library.artists, id: \.id, name: \.name)
        }
        .navigationTitle("Artists")
        .searchable(text: $query, prompt: "Find in Artists")
    }

    private var filtered: [Artist] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return library.artists }
        let folded = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return library.artists.filter { $0.searchKey.contains(folded) }
    }
}

struct ArtistDetailView: View {
    @Environment(PlayerController.self) private var player
    @Environment(LibraryStore.self) private var library
    /// The artist as opened; `artist` is the library's current copy, so new covers show at once.
    let opened: Artist

    init(artist: Artist) { opened = artist }

    private var artist: Artist { library.artists.first { $0.id == opened.id } ?? opened }
    // Two columns on a portrait iPhone, four or five when it is turned sideways.
    private let columns = [GridItem(.adaptive(minimum: 155), spacing: 16)]

    var body: some View {
        ScrollView {
            HStack(spacing: 14) {
                Button { player.play(artist.albums.flatMap(\.tracks)) } label: {
                    Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                Button { player.shufflePlay(artist.albums.flatMap(\.tracks)) } label: {
                    Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .tint(Theme.accent)
            .padding(.horizontal, 20)

            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(artist.albums) { album in
                    NavigationLink(value: album) { AlbumTile(album: album) }
                        .buttonStyle(.plain)
                }
            }
            .padding(20)
        }
        .navigationTitle(artist.name)
    }
}

struct SongsView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player
    var hiResOnly = false
    @State private var query = ""
    /// The A–Z strip's letters, worked out when the library changes rather than on every redraw.
    @State private var index: [(key: String, id: String)] = []

    var body: some View {
        let songs = self.songs
        ScrollViewReader { proxy in
            List {
                if !songs.isEmpty {
                    HStack(spacing: 14) {
                        Button { player.play(songs) } label: {
                            Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                        }
                        Button { player.shufflePlay(songs) } label: {
                            Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                    .listRowSeparator(.hidden)
                }
                ForEach(Array(songs.enumerated()), id: \.element.id) { index, track in
                    TrackRow(track: track)
                        .onTapGesture { player.play(songs, startAt: index) }
                        .contextMenu { TrackContextMenu(tracks: [track]) }
                        .id(track.id)
                }
            }
            .listStyle(.plain)
            .overlay(alignment: .trailing) {
                if query.isEmpty && songs.count > IndexLetter.minimumItems && !index.isEmpty {
                    AlphabetIndexBar(keys: index.map(\.key)) { key in
                        if let target = index.first(where: { $0.key == key }) {
                            proxy.scrollTo(target.id, anchor: .top)
                        }
                    }
                    .padding(.trailing, 2)
                }
            }
        }
        .task(id: "\(library.tracks.count)|\(library.isScanning)|\(hiResOnly)") {
            let all = hiResOnly ? library.tracks.filter(\.isHiRes) : library.tracks
            index = IndexLetter.firstIDs(all, id: \.id, name: \.displayTitle)
        }
        .navigationTitle(hiResOnly ? "Hi-Res & DSD" : "Songs")
        .searchable(text: $query, prompt: "Find in Songs")
    }

    private var songs: [Track] {
        var list = library.tracks
        if hiResOnly { list = list.filter(\.isHiRes) }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return list }
        let folded = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return list.filter { $0.matchesNormalizedQuery(folded) }
    }
}

struct SearchView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player
    @State private var query = ""

    var body: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        List {
            if trimmed.isEmpty {
                Text("Search your artists, albums and songs.")
                    .foregroundStyle(.secondary)
            } else {
                let artists = library.artists.filter { $0.searchKey.contains(folded) }.prefix(5)
                let albums = library.albums.filter { $0.searchKey.contains(folded) }.prefix(8)
                let songs = library.tracks.filter { $0.matchesNormalizedQuery(folded) }.prefix(50)
                if !artists.isEmpty {
                    Section("Artists") {
                        ForEach(Array(artists)) { a in
                            NavigationLink(value: a) {
                                HStack(spacing: 12) {
                                    ArtworkView(key: a.artworkKey, size: 44, cornerRadius: 22, title: a.name)
                                    Text(a.name)
                                }
                            }
                        }
                    }
                }
                if !albums.isEmpty {
                    Section("Albums") {
                        ForEach(Array(albums)) { a in
                            NavigationLink(value: a) {
                                HStack(spacing: 12) {
                                    ArtworkView(key: a.artworkKey, size: 44, cornerRadius: 5, title: a.title)
                                    VStack(alignment: .leading) {
                                        Text(a.title).lineLimit(1)
                                        Text(a.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                            }
                        }
                    }
                }
                if !songs.isEmpty {
                    let list = Array(songs)
                    Section("Songs") {
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, t in
                            TrackRow(track: t)
                                .onTapGesture { player.play(list, startAt: i) }
                                .contextMenu { TrackContextMenu(tracks: [t]) }
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Search")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Artists, Albums, Songs")
        .musicDestinations()
    }
}

/// The Library rows on iPhone. They open by value, like albums and artists: a row that opened its screen directly
/// sat outside the stack's path, so an album or artist opened from that screen went in underneath it and the tap
/// seemed to do nothing (Builds 24 and 25 in the iOS 27.2 Simulator).
enum LibraryRoute: Hashable {
    case favourites, playlists, artists, albums, songs, genres, hiRes, folders

    @ViewBuilder
    var screen: some View {
        switch self {
        case .favourites: SmartListView(kind: .favourites)
        case .playlists: PlaylistsView()
        case .artists: ArtistsView()
        case .albums: AlbumsView()
        case .songs: SongsView()
        case .genres: GenresView()
        case .hiRes: SongsView(hiResOnly: true)
        case .folders: FolderBrowserView(relativePath: "")
        }
    }
}

extension View {
    /// Opens albums and artists. Goes once on the first screen of every NavigationStack that lists them.
    func musicDestinations() -> some View {
        navigationDestination(for: Album.self) { AlbumDetailView(album: $0).hidesBarUnderPlayer() }
            .navigationDestination(for: Artist.self) { ArtistDetailView(artist: $0).hidesBarUnderPlayer() }
    }
}

/// Only mutated on the main thread; background work hands results back to main.
extension ImportController: @unchecked Sendable {}
