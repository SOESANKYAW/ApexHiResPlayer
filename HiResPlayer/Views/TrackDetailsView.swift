import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Shows Track Details or the Cover sheet when a song menu asks for it. Attached to the root view and to
/// Now Playing (which covers the root view); `enabled` keeps the one behind from answering too.
struct TrackDetailsPresenter: ViewModifier {
    var enabled = true
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player
    @State private var shown: Track?
    @State private var coverFor: Track?

    func body(content: Content) -> some View {
        content
            .onChange(of: TrackDetailsRequest.shared.track) { _, track in
                guard enabled, let track else { return }
                TrackDetailsRequest.shared.track = nil
                shown = track
            }
            .onChange(of: CoverRequest.shared.track) { _, track in
                guard enabled, let track else { return }
                CoverRequest.shared.track = nil
                coverFor = track
            }
            .sheet(item: $shown) { track in
                TrackDetailsView(track: track)
                    .presentationDetents([.medium, .large])
            }
            .sheet(item: $coverFor) { track in
                CoverSearchView(track: track)
                    .environment(library)
                    .environment(player)
            }
    }
}

/// Asks the screen in front to open the Cover sheet for a song (a menu can't present a sheet itself).
@Observable
final class CoverRequest {
    static let shared = CoverRequest()
    var track: Track?
}

/// Everything known about one song file, without playing it ("stats for nerds").
struct TrackDetailsView: View {
    let track: Track
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    row("Title", track.displayTitle)
                    row("Artist", track.artist)
                    row("Album", track.album)
                    row("Album Artist", track.albumArtist)
                    row("Composer", track.composer)
                    row("Genre", track.genre)
                    row("Year", track.year)
                    row("Track", track.trackNumber.map { n in track.discNumber.map { "\(n) (disc \($0))" } ?? "\(n)" })
                } header: {
                    Text("Tags")
                }

                Section {
                    row("Quality", track.qualityLabel)
                    row("Format", track.formatDetail)
                    row("Codec", track.formatName)
                    row("Sample Rate", track.isDSD
                        ? String(format: "%.4f MHz (1-bit)", track.sampleRate / 1_000_000)
                        : Track.rateString(track.sampleRate))
                    row("Bit Depth", track.isDSD ? "1-bit" : track.bitDepth.map { "\($0)-bit" })
                    row("Channels", channelText)
                    row("Bitrate", track.bitrate.flatMap { $0 > 0 ? "\(Int($0.rounded())) kbps" : nil })
                    row("Length", formatTime(track.duration))
                } header: {
                    Text("Audio")
                }

                Section {
                    row("Track Gain", track.rgTrackGain.map { String(format: "%+.2f dB", $0) })
                    row("Track Peak", track.rgTrackPeak.map(peakText))
                    row("Album Gain", track.rgAlbumGain.map { String(format: "%+.2f dB", $0) })
                    row("Album Peak", track.rgAlbumPeak.map(peakText))
                } header: {
                    Text("ReplayGain")
                } footer: {
                    if track.rgTrackGain == nil && track.rgAlbumGain == nil {
                        Text(LoudnessStore.shared.entry(for: track) == nil
                             ? "No ReplayGain tags in this file. Settings > Equal Loudness > Scan Loudness can measure it."
                             : "No ReplayGain tags in this file, so the measured values below are used.")
                    }
                }

                if let scan = LoudnessStore.shared.entry(for: track) {
                    Section {
                        row("Loudness", String(format: "%.1f LUFS", scan.lufs))
                        row("Track Gain", String(format: "%+.2f dB", scan.trackGain))
                        row("True Peak", peakText(scan.peak))
                        row("Album Gain", scan.albumGain.map { String(format: "%+.2f dB", $0) })
                        row("Album Peak", scan.albumPeak.map(peakText))
                    } header: {
                        Text("Measured by Scan Loudness")
                    }
                }

                Section {
                    row("File", track.fileName)
                    row("Folder", track.folderPath.isEmpty ? "(top level)" : track.displayFolderPath)
                    row("Size", ByteCountFormatter.string(fromByteCount: track.fileSize, countStyle: .file))
                    row("Modified", track.modified.formatted(date: .abbreviated, time: .shortened))
                    if let start = track.cueStart {
                        row("CUE Part", "\(formatTime(start)) to \(track.cueEnd.map(formatTime) ?? "end") of the album file")
                    }
                    row("Artwork", artworkText)
                    Button(copied ? "Copied" : "Copy File Path") {
                        // A linked folder's song: its real place on disk, not the app's "ext:<UUID>" name for it.
                        UIPasteboard.general.string = track.isExternalLinked ? track.url.path : track.filePath
                        copied = true
                    }
                } header: {
                    Text("File")
                }

                Section {
                    row("Plays", "\(PlayStats.shared.count(for: track.relativePath))")
                    row("Last Played", PlayStats.shared.entries[track.relativePath]
                        .map { $0.last.formatted(date: .abbreviated, time: .shortened) })
                    row("Favourite", FavouritesStore.shared.contains(track) ? "Yes" : "No")
                } header: {
                    Text("Listening")
                }
            }
            .navigationTitle("Track Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    @ViewBuilder
    private func row(_ label: String, _ value: String?) -> some View {
        if let value, !value.trimmingCharacters(in: .whitespaces).isEmpty {
            LabeledContent(label) {
                Text(value)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
        }
    }

    private var channelText: String {
        switch track.channels {
        case 1: return "Mono"
        case 2: return "Stereo"
        default: return "\(track.channels) channels"
        }
    }

    private func peakText(_ peak: Double) -> String {
        guard peak > 0 else { return String(format: "%.6f", peak) }
        return String(format: "%.6f (%.2f dBFS)", peak, 20 * log10(peak))
    }

    private var artworkText: String {
        guard let key = track.artworkKey else { return "None" }
        if key.hasPrefix(CoverStore.keyPrefix) { return "Added by you" }
        return key.hasPrefix("emb:") ? "Embedded in the file" : "From \((key as NSString).lastPathComponent)"
    }
}

/// Find a cover on MusicBrainz / the Cover Art Archive, or use an own picture. Saved for the whole album on this
/// device (or for one song without an album name); the music files are never changed.
struct CoverSearchView: View {
    let track: Track
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player

    enum Phase: Equatable {
        case loading, results, empty
        /// The starting words were only a stand-in such as "Track 02": nothing was searched.
        case needsWords
        case failed(String)
    }

    @State private var query = ""
    @State private var searchedFor = ""
    /// The words the sheet started with (from the tags), so only words the user typed are remembered.
    @State private var suggested = ""
    @State private var phase: Phase = .loading
    /// The singer named exactly in the words, and that singer's albums ("Albums by …").
    @State private var artist: CoverSearch.ArtistMatch?
    @State private var artistAlbums: [CoverCandidate] = []
    /// "Other results": the album and song search.
    @State private var results: [CoverCandidate] = []
    /// Only a singer's name was searched: the other results wait for "Show Other Results".
    @State private var othersWaiting = false
    /// "Show Other Results" was tapped for these words (Try Again keeps them).
    @State private var wantsOthers = false
    /// The singer's albums are shown and the other results are still being searched.
    @State private var loadingOthers = false
    /// "No singer with exactly this name."
    @State private var noSuchSinger = false
    /// The singer half of the last search, for "Show Other Results".
    @State private var step: CoverSearch.ArtistStep?
    /// "Search the Web" was tapped: show how to bring a picture back.
    @State private var searchedWeb = false
    /// "Show All" was tapped for the singer's covers.
    @State private var allArtistAlbums = false
    /// Tiles whose picture isn't in the archive (a real 404): hidden.
    @State private var missing: Set<String> = []
    /// Parts of the search MusicBrainz couldn't answer this time.
    @State private var missingParts: Set<CoverSearch.Part> = []
    /// The search has run for 4 s (MusicBrainz is busy or slow): the waiting text says so, calmly.
    @State private var slow = false
    @State private var slowTask: Task<Void, Never>?
    /// The album answer is shown and the song answer is still coming (it joins below).
    @State private var loadingMore = false
    @FocusState private var fieldFocused: Bool
    /// Goes up with every search, so a late answer of an older one is not shown.
    @State private var searchID = 0
    /// "Try Again" for the missing part is running; the found covers stay.
    @State private var fillingIn = false
    @State private var recentWords: [String] = []
    /// Pictures already added on this device (hashes), newest first.
    @State private var yourCovers: [String] = []
    @State private var searchTask: Task<Void, Never>?
    @State private var started = false
    @State private var saving = false
    /// Shown above the grid when a picked or chosen picture couldn't be used.
    @State private var saveError: String?
    @State private var photoItem: PhotosPickerItem?
    @State private var choosingFile = false
    @State private var hasOwnCover = false
    @ScaledMetric(relativeTo: .body) private var tileWidth: CGFloat = 140

    private var visible: [CoverCandidate] { results.filter { !missing.contains($0.id) } }
    private var artistPreview: (shown: [CoverCandidate], total: Int) {
        CoverSearch.artistPreview(artistAlbums, hidden: missing, expanded: allArtistAlbums)
    }
    private var hasArtist: Bool {
        [track.artist, track.albumArtist].contains { !($0 ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }
    private var hasAlbum: Bool { !(track.album ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    /// The song's artist tags (album artist, artist); the search uses those that are in the words.
    private var tags: [String] { [track.albumArtist, track.artist].compactMap { $0 } }
    private var recentStore: RecentCoverSearches { RecentCoverSearches() }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    searchField
                    if !recentWords.isEmpty { recentChips }
                    // Gone once the words found a singer.
                    if !hasArtist && artist == nil {
                        Text("Add the artist's name for better results.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ownPictureButtons
                    if !yourCovers.isEmpty { yourCoversRow }
                    if let saveError {
                        Label(saveError, systemImage: "exclamationmark.triangle")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    }
                    content
                    Text(footer)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding()
            }
            .disabled(saving)
            .overlay {
                if saving {
                    ProgressView("Saving cover…")
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
            .navigationTitle("Cover")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { SheetCloseButton(title: "Close") { close() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Search") { startSearch() }
                        .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || saving)
                }
            }
        }
        .task {
            hasOwnCover = library.covers.hasOwnCover(for: track)
            yourCovers = library.covers.recentPictures()
            recentWords = recentStore.all
            guard !started else { return }
            started = true
            suggested = CoverSearch.suggestedQuery(for: track)
            if CoverSearch.isGenericName(suggested) {
                // "Track 02" finds random covers: ask for a name instead, with the cursor in the field.
                query = ""
                phase = .needsWords
                fieldFocused = true
            } else {
                query = suggested
                startSearch()
            }
        }
        // Mac and iPad: a page-sized window, so at least two rows of covers show.
        .presentationSizing(.page)
        .onDisappear {
            searchTask?.cancel()
            slowTask?.cancel()
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            Task {
                saving = true
                let data = try? await item.loadTransferable(type: Data.self)
                await use(data, from: "photo")
            }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            Task {
                saving = true
                let data = await Task.detached(priority: .userInitiated) { CoverSearchView.readPicture(url) }.value
                await use(data, from: "file")
            }
        }
    }

    // MARK: Pieces

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Album and artist", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($fieldFocused)
                .onSubmit { startSearch() }
                .accessibilityLabel("Search words")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// The last words the user found covers with. One tap searches them again.
    private var recentChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(recentWords, id: \.self) { words in
                    Button {
                        query = words
                        startSearch()
                    } label: {
                        Label(words, systemImage: "clock.arrow.circlepath")
                            .font(.subheadline)
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .accessibilityLabel("Search again for \(words)")
                }
                Button("Clear") {
                    recentStore.clear()
                    recentWords = []
                }
                .font(.subheadline)
                .accessibilityLabel("Clear recent searches")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recent searches")
    }

    /// Covers already added on this device: one tap uses the same picture here too, without searching.
    private var yourCoversRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Your Covers")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(yourCovers, id: \.self) { hash in
                        OwnCoverTile(hash: hash, side: tileWidth * 0.6) { useYourCover(hash) }
                    }
                }
            }
        }
    }

    /// Your own picture: one row when it fits, otherwise a 2 x 2 grid, so the covers stay near the top on an iPhone.
    private var ownPictureButtons: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    photosButton
                    fileButton
                    webButton
                    pasteButton
                }
                Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        photosButton
                        fileButton
                    }
                    GridRow {
                        webButton
                        pasteButton
                    }
                }
            }
            if searchedWeb {
                Text(pasteHelp)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if hasOwnCover {
                Button(role: .destructive) {
                    library.covers.remove(for: track)
                    coversChanged()
                    close()
                } label: {
                    Label("Remove My Cover", systemImage: "trash")
                }
            }
        }
        .buttonStyle(.bordered)
    }

    /// `short` is used when the full title does not fit, e.g. with very large text.
    private func ownLabel(_ title: String, _ icon: String, short: String? = nil) -> some View {
        ViewThatFits(in: .horizontal) {
            Label(title, systemImage: icon)
            if let short { Label(short, systemImage: icon) }
        }
        .font(.subheadline)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        // With the bordered button's own padding this makes a 44 pt target.
        .frame(maxWidth: .infinity, minHeight: 30, maxHeight: .infinity)
    }

    private var photosButton: some View {
        PhotosPicker(selection: $photoItem, matching: .images) { ownLabel("Choose from Photos", "photo.on.rectangle", short: "Photos") }
    }

    private var fileButton: some View {
        Button { choosingFile = true } label: { ownLabel("Choose File…", "folder") }
    }

    /// Opens the default browser with an image search for the words, only when tapped.
    private var webButton: some View {
        Button {
            let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = CoverSearch.webSearchURL(words.isEmpty ? suggested : words) else { return }
            searchedWeb = true
            openURL(url)
        } label: { ownLabel("Search the Web", "globe") }
        .accessibilityHint("Opens an image search in your browser")
    }

    #if targetEnvironment(macCatalyst)
    private var pasteHelp: String { "Copy a picture in the browser, come back and tap Paste Picture." }

    private var pasteButton: some View {
        Button {
            let board = UIPasteboard.general
            let data = board.image?.pngData()
            let address = board.url?.absoluteString ?? board.string
            Task {
                saving = true
                if let data {
                    await use(data, from: "paste")
                } else {
                    await usePictureAddress(address)
                }
            }
        } label: { ownLabel("Paste Picture", "doc.on.clipboard") }
    }
    #else
    private var pasteHelp: String { "Copy a picture in the browser, come back and tap Paste." }

    /// The system Paste button: reading the clipboard this way asks no permission.
    private var pasteButton: some View {
        PasteButton(supportedContentTypes: [.image, .url, .plainText]) { providers in
            let box = ProviderBox(providers)
            Task { @MainActor in await pasted(box.providers) }
        }
        .labelStyle(.titleAndIcon)
        .buttonBorderShape(.capsule)
        .tint(Theme.accent)
        .frame(maxWidth: .infinity, minHeight: 44)
    }
    #endif

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            waiting
                .frame(maxWidth: .infinity, minHeight: 120)
        case .needsWords:
            Label("Type the singer or album name", systemImage: "character.cursor.ibeam")
                .font(.headline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 120)
        case .failed(let message):
            VStack(spacing: 12) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.title)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(message)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Button("Try Again") { startSearch() }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
            }
            .frame(maxWidth: .infinity, minHeight: 120)
        case .empty:
            nothingFound
        case .results:
            if !missingParts.isEmpty && !loadingMore { missingNote }
            if let artist { artistSection(artist) }
            otherResults
            if loadingMore { waiting }
        }
    }

    /// "Searching…", and after 4 s a calm word that the service is busy; what is shown stays usable.
    private var waiting: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(slow ? "Still searching. The cover service is busy." : "Searching…")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }

    private func grid(_ list: [CoverCandidate]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: tileWidth, maximum: tileWidth + 30), spacing: 14, alignment: .top)],
                  alignment: .leading, spacing: 18) {
            ForEach(list) { candidate in
                CoverTile(candidate: candidate, onMissing: { missing.insert(candidate.id) }) {
                    pick(candidate)
                }
            }
        }
    }

    private func webNote(_ text: String) -> some View {
        Label(text, systemImage: "globe")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// "Albums by …", shown as soon as they arrive.
    @ViewBuilder
    private func artistSection(_ artist: CoverSearch.ArtistMatch) -> some View {
        sectionTitle("Albums by \(artist.name)")
        if artistAlbums.isEmpty {
            if !missingParts.contains(.artistAlbums) {
                webNote("MusicBrainz knows \(artist.name) but has no albums for this singer. Try Search the Web above.")
            }
        } else if artistPreview.total == 0 {
            webNote("None of \(artist.name)'s albums has a cover in the Cover Art Archive. Try Search the Web above.")
        } else {
            let preview = artistPreview
            grid(preview.shown)
            if preview.shown.count < preview.total {
                Button("Show All \(preview.total)") { allArtistAlbums = true }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Show all \(preview.total) albums by \(artist.name)")
            }
        }
    }

    @ViewBuilder
    private var otherResults: some View {
        if othersWaiting {
            Button {
                showOtherResults()
            } label: {
                Label("Show Other Results", systemImage: "magnifyingglass")
            }
            .buttonStyle(.bordered)
            .accessibilityHint("Searches album and song names too")
        } else if loadingOthers {
            waiting
        } else {
            if artist != nil, !visible.isEmpty { sectionTitle("Other results") }
            if noSuchSinger {
                Text("No singer with exactly this name. These are similar results.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !visible.isEmpty {
                grid(visible)
            } else if artist == nil {
                nothingFound
            }
        }
    }

    /// Some of the search couldn't be read: say so, and ask again only for that part.
    private var missingNote: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { missingNoteParts }
            VStack(alignment: .leading, spacing: 8) { missingNoteParts }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private var missingNoteParts: some View {
        Label(fillingIn
              ? (slow ? "Still searching. The cover service is busy." : "Searching…")
              : "Some results are missing: the cover service is busy.",
              systemImage: "exclamationmark.arrow.triangle.2.circlepath")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        if fillingIn {
            ProgressView()
        } else {
            Button("Try Again") { startSearch(fillIn: true) }
                .buttonStyle(.bordered)
                .accessibilityHint("Asks MusicBrainz only for the missing results")
        }
    }

    private var nothingFound: some View {
        VStack(spacing: 8) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.title)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("No covers found for “\(searchedFor)”.")
                .font(.headline)
                .multilineTextAlignment(.center)
            Text("Try other words, such as the album name alone, or the artist's name in another spelling. You can also choose your own picture above.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 120)
        .accessibilityElement(children: .combine)
    }

    private var footer: String {
        let scope = hasAlbum
            ? "The cover is used for the whole album “\(track.displayAlbum)” on this device."
            : "The cover is used only for this song on this device, because it has no album name."
        return scope + " Your music files are not changed. Searching sends the search words to MusicBrainz and the Cover Art Archive;"
            + " Search the Web sends them to DuckDuckGo in your browser."
    }

    // MARK: Actions

    /// Searches the words in the field: the singer first (shown as soon as found), then the album and song search.
    /// `fillIn` keeps the covers shown and asks only for the missing part (answers already read are kept by
    /// `MusicBrainzCache`).
    private func startSearch(fillIn: Bool = false) {
        let q = fillIn ? searchedFor : query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searchTask?.cancel()
        searchedFor = q
        saveError = nil
        loadingOthers = false
        loadingMore = false
        startSlowClock()
        if fillIn {
            fillingIn = true
        } else {
            fillingIn = false
            phase = .loading
            artist = nil
            artistAlbums = []
            results = []
            othersWaiting = false
            wantsOthers = false
            noSuchSinger = false
            missingParts = []
            step = nil
            allArtistAlbums = false
        }
        let typed = CoverSearch.comparable(q) != CoverSearch.comparable(suggested)
        let tags = self.tags
        let onAlbums: @Sendable (CoverSearch.Results) -> Void = albumsArrived(fillIn: fillIn)
        searchTask = Task {
            defer { if !Task.isCancelled { fillingIn = false; loadingOthers = false; loadingMore = false; stopSlowClock() } }
            do {
                let first = try await CoverSearch.findArtist(q, tags: tags)
                guard !Task.isCancelled else { return }
                step = first
                if !fillIn || first.results.artistAlbums.count >= artistAlbums.count {
                    artist = first.results.artist
                    artistAlbums = first.results.artistAlbums
                }
                if first.results.othersWaiting && !wantsOthers {
                    show(first.results, fillIn: fillIn)
                    remember(q, typed: typed)
                    return
                }
                if !fillIn, first.results.artist != nil {
                    missingParts = first.results.missing
                    phase = .results
                    loadingOthers = true
                }
                let found = try await CoverSearch.finish(first, onAlbums: onAlbums)
                guard !Task.isCancelled else { return }
                show(found, fillIn: fillIn)
                remember(q, typed: typed)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                // The rest failed: keep what is shown (the singer's albums, or covers already found), with its note.
                if artist != nil || (fillIn && !results.isEmpty) {
                    missingParts.formUnion([.albums, .songs])
                    phase = .results
                    return
                }
                results = []
                missingParts = []
                phase = .failed(error as? CoverSearch.Failure == .offline
                    ? "Couldn't reach MusicBrainz. Check the internet connection, then try again."
                    : "MusicBrainz is busy right now. Wait a moment, then try again.")
            }
        }
    }

    /// "Show Other Results": the album and song search for words that were only a singer's name.
    private func showOtherResults() {
        guard let step else { return startSearch() }
        searchTask?.cancel()
        wantsOthers = true
        othersWaiting = false
        loadingOthers = true
        loadingMore = false
        startSlowClock()
        let onAlbums: @Sendable (CoverSearch.Results) -> Void = albumsArrived(fillIn: false)
        searchTask = Task {
            defer { if !Task.isCancelled { loadingOthers = false; loadingMore = false; stopSlowClock() } }
            do {
                let found = try await CoverSearch.finish(step, onAlbums: onAlbums)
                guard !Task.isCancelled else { return }
                show(found, fillIn: false)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                missingParts.formUnion([.albums, .songs])
            }
        }
    }

    /// The waiting text turns calm-but-honest after 4 s.
    private func startSlowClock() {
        slowTask?.cancel()
        slow = false
        slowTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled { slow = true }
        }
    }

    private func stopSlowClock() {
        slowTask?.cancel()
        slow = false
    }

    /// Shows the album answer while the song answer is still coming; the songs join below it.
    private func albumsArrived(fillIn: Bool) -> @Sendable (CoverSearch.Results) -> Void {
        searchID += 1
        let id = searchID
        return { early in
            Task { @MainActor in
                guard searchID == id else { return }
                show(early, fillIn: fillIn)
                loadingOthers = false
                loadingMore = true
            }
        }
    }

    /// Puts a search's answer on screen. When asking again (`fillIn`), a smaller answer doesn't replace what is shown.
    private func show(_ found: CoverSearch.Results, fillIn: Bool) {
        if !fillIn || found.candidates.count >= artistAlbums.count + results.count {
            missing = missing.intersection(found.candidates.map(\.id))
            artist = found.artist
            artistAlbums = found.artistAlbums
            results = found.others
            othersWaiting = found.othersWaiting && !wantsOthers
            noSuchSinger = found.noSuchSinger
            missingParts = found.missing
        }
        phase = artist == nil && results.isEmpty ? .empty : .results
    }

    /// Remembers words the user typed that found covers.
    private func remember(_ words: String, typed: Bool) {
        guard typed, !(artistAlbums.isEmpty && results.isEmpty) else { return }
        recentStore.add(words)
        recentWords = recentStore.all
    }

    /// Uses a picture from "Your Covers" for this song or album: the same saved file, works offline.
    private func useYourCover(_ hash: String) {
        guard library.covers.use(hash: hash, for: track) != nil else {
            saveError = "This cover is no longer on this device."
            yourCovers = library.covers.recentPictures()
            return
        }
        coversChanged()
        close()
    }

    private func pick(_ candidate: CoverCandidate) {
        saving = true
        saveError = nil
        Task {
            do {
                let data = try await CoverSearch.coverData(for: candidate)
                await use(data, from: "search")
            } catch {
                saving = false
                saveError = error as? CoverSearch.Failure == .offline
                    ? "Couldn't download this cover. Check the internet connection, then try again."
                    : "This cover couldn't be downloaded. Try another one."
            }
        }
    }

    /// Makes the picture a cover (downsized JPEG, no metadata), saves it and closes.
    private func use(_ data: Data?, from source: String) async {
        guard let data, !data.isEmpty else {
            saving = false
            saveError = source == "paste" ? "There is no picture on the clipboard." : "Couldn't read this picture."
            return
        }
        guard data.count <= CoverStore.maxBytes else {
            saving = false
            saveError = "This picture is too big (over 15 MB). Choose a smaller one."
            return
        }
        let jpeg = await Task.detached(priority: .userInitiated) { CoverStore.normalizedJPEG(from: data) }.value
        guard let jpeg else {
            saving = false
            saveError = "This isn't a picture the app can read. Choose a JPEG, PNG or HEIC picture."
            return
        }
        guard library.covers.store(jpeg: jpeg, for: track) != nil else {
            saving = false
            saveError = "Couldn't save the cover. The device may be full."
            return
        }
        coversChanged()
        saving = false
        close()
    }

    private func coversChanged() {
        library.coversChanged()
        player.refreshArtwork(from: library)
    }

    private func close() {
        searchTask?.cancel()
        dismiss()
    }

    /// A picture or a picture's address from the system Paste button.
    private func pasted(_ providers: [NSItemProvider]) async {
        saving = true
        if let image = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }) {
            await use(await Self.loadData(image), from: "paste")
            return
        }
        var address: String?
        if let link = providers.first(where: { $0.canLoadObject(ofClass: URL.self) }) {
            address = await Self.loadURL(link)?.absoluteString
        } else if let text = providers.first(where: { $0.canLoadObject(ofClass: String.self) }) {
            address = await Self.loadText(text)
        }
        await usePictureAddress(address)
    }

    /// The clipboard held an address instead of a picture: loaded only when it is https and a picture.
    private func usePictureAddress(_ address: String?) async {
        let copyPicture = "Copy the picture itself, then paste."
        guard let url = CoverSearch.pastedPictureURL(address) else {
            saving = false
            saveError = (address ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "There is no picture on the clipboard. " + copyPicture : copyPicture
            return
        }
        do {
            guard let data = try await CoverSearch.downloadPastedPicture(url) else {
                saving = false
                saveError = copyPicture
                return
            }
            await use(data, from: "paste")
        } catch {
            saving = false
            saveError = error as? CoverSearch.Failure == .offline
                ? "Couldn't load the picture from this address. Check the internet connection, or " + copyPicture.lowercased()
                : copyPicture
        }
    }

    nonisolated private static func loadData(_ provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { done in
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in done.resume(returning: data) }
        }
    }

    nonisolated private static func loadURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { done in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
        }
    }

    nonisolated private static func loadText(_ provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { done in
            _ = provider.loadObject(ofClass: String.self) { text, _ in done.resume(returning: text) }
        }
    }

    /// Reads a picture chosen in Files (security-scoped), refusing ones over the size limit.
    nonisolated static func readPicture(_ url: URL) -> Data? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > CoverStore.maxBytes {
            return Data(count: CoverStore.maxBytes + 1)
        }
        return try? Data(contentsOf: url)
    }
}

/// One search result: the album's picture, title, artist and year. Tells the sheet when the archive has no picture
/// (a real 404). When the picture couldn't be loaded for another reason the tile stays, and a tap loads it again.
private struct CoverTile: View {
    let candidate: CoverCandidate
    var onMissing: () -> Void
    var onPick: () -> Void

    private enum Load: Equatable {
        case loading
        case loaded(UIImage)
        case failed
    }

    @State private var load: Load = .loading
    @State private var attempt = 0

    var body: some View {
        Button {
            switch load {
            case .loaded: onPick()
            case .failed:
                load = .loading
                attempt += 1
            case .loading: break
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Color(.secondarySystemFill)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay { picture }
                    .clipShape(RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous))
                Text(candidate.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Text(candidate.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let year = candidate.year {
                    Text(year)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(load == .loading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([candidate.title, candidate.artist, candidate.year].compactMap { $0 }
            + (load == .failed ? ["picture not loaded"] : [])).joined(separator: ", "))
        .accessibilityHint(load == .failed ? "Loads the picture again" : "Uses this cover")
        .accessibilityAddTraits(.isButton)
        .help(load == .failed ? "Load this picture again" : "Use this cover")
        .task(id: "\(candidate.id)#\(attempt)") {
            guard let outcome = try? await CoverSearch.loadThumbnail(candidate.imageURL(size: 250)),
                  !Task.isCancelled else { return }
            switch outcome {
            case .picture(let data):
                if let image = UIImage(data: data) { load = .loaded(image) } else { load = .failed }
            case .notThere:
                onMissing()
            case .failed:
                load = .failed
            }
        }
    }

    @ViewBuilder
    private var picture: some View {
        switch load {
        case .loading:
            ProgressView()
        case .loaded(let image):
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        case .failed:
            VStack(spacing: 6) {
                Image(systemName: "arrow.clockwise")
                    .font(.title3)
                Text("Tap to load")
                    .font(.caption)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(.secondary)
            .padding(6)
        }
    }
}

/// A cover already added on this device, in the "Your Covers" row.
private struct OwnCoverTile: View {
    let hash: String
    let side: CGFloat
    var onPick: () -> Void
    @State private var image: UIImage?

    var body: some View {
        Button(action: onPick) {
            Color(.secondarySystemFill)
                .frame(width: side, height: side)
                .overlay {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Your cover")
        .accessibilityHint("Uses this picture for this song or album")
        .help("Use this cover")
        .task(id: hash) {
            let key = CoverStore.keyPrefix + hash
            let pixels = Int(side * 3)
            image = await Task.detached(priority: .userInitiated) {
                ArtworkStore.shared.image(for: key, maxPixels: pixels)
            }.value
        }
    }
}

/// Carries the Paste button's item providers to the main actor.
private struct ProviderBox: @unchecked Sendable {
    let providers: [NSItemProvider]
    init(_ providers: [NSItemProvider]) { self.providers = providers }
}
