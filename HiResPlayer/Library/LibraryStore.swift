import CoreSpotlight
import Foundation
import Observation
import SFBAudioEngine
import UIKit
import UniformTypeIdentifiers

/// The music library: every audio file under the app's Documents folder, read once and cached.
///
/// Documents is visible in the Files app ("On My iPhone > Apex Hi-Res Player") and in Finder on the Mac,
/// so music can also be dragged in from a computer with a cable.
@Observable
final class LibraryStore {
    static let musicRoot: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    private(set) var tracks: [Track] = []
    private(set) var albums: [Album] = []
    private(set) var artists: [Artist] = []
    private(set) var isScanning = false
    private(set) var scanProgress: (done: Int, total: Int) = (0, 0)
    private(set) var tracksByPath: [String: Track] = [:]
    /// Everything, including album files hidden behind a CUE sheet (this is what gets cached).
    /// Keeps each file's own artwork key: covers added in the app are only laid over the lists above.
    @ObservationIgnored private(set) var allTracks: [Track] = []
    /// Covers added by the user, shown over the files' own artwork.
    @ObservationIgnored let covers: CoverStore

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var rescanRequested = false
    /// File name → songs with that name, for `findTrack(matching:)`. Built when first needed after each scan.
    @ObservationIgnored private var nameIndex: [String: [Track]]?
    /// The app's own library keeps Spotlight up to date; a test's library never touches it.
    @ObservationIgnored private var indexesSpotlight = false

    static var supportedExtensions: Set<String> {
        var exts = Set(AudioDecoder.supportedPathExtensions.map { $0.lowercased() })
        exts.formUnion(DSDDecoder.supportedPathExtensions.map { $0.lowercased() })
        // Module/tracker formats are supported by the library but are not music files people expect here.
        exts.subtract(["mod", "it", "s3m", "xm"])
        return exts
    }

    private static var cacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("library.json")
    }

    init() {
        covers = .shared
        indexesSpotlight = true
        if let data = try? Data(contentsOf: LibraryStore.cacheURL),
           let cached = try? JSONDecoder().decode([Track].self, from: data) {
            apply(cached)
        }
    }

    /// For tests: these tracks and covers, without reading or writing the cached library.
    init(tracks: [Track], covers: CoverStore) {
        self.covers = covers
        apply(tracks)
    }

    /// Scans Documents for new, changed and deleted files. Cheap when nothing changed.
    func rescan() {
        if isScanning {
            rescanRequested = true
            return
        }
        isScanning = true
        let previous = Dictionary(allTracks.filter { !$0.isCueTrack }.map { ($0.relativePath, $0) },
                                  uniquingKeysWith: { a, _ in a })
        // The library lives for the whole app, so capturing it strongly is fine.
        scanTask = Task.detached(priority: .utility) { [self] in
            let result = await LibraryScanner.scan(previous: previous) { done, total in
                DispatchQueue.main.async { self.scanProgress = (done, total) }
            }
            await MainActor.run {
                self.apply(result)
                self.isScanning = false
                self.save()
                if self.rescanRequested {
                    self.rescanRequested = false
                    self.rescan()
                }
            }
        }
    }

    func track(atRelativePath path: String) -> Track? { tracksByPath[path] }

    /// The song a playlist entry points at: the same path, or, when the file has moved or the playlist came
    /// from another player or computer, the song with the same file name in the most similar folders.
    /// A file name alone is only trusted when no other song has that name.
    func findTrack(matching path: String) -> Track? {
        if let track = tracksByPath[path] { return track }
        let parts = LibraryStore.matchComponents(path)
        guard let name = parts.last else { return nil }
        if nameIndex == nil {
            var index: [String: [Track]] = [:]
            for track in tracks {
                if let fileName = LibraryStore.matchComponents(track.relativePath).last {
                    index[fileName, default: []].append(track)
                }
            }
            nameIndex = index
        }
        guard let candidates = nameIndex?[name], !candidates.isEmpty else { return nil }
        var best: Track?
        var bestScore = 0
        for track in candidates {
            let other = LibraryStore.matchComponents(track.relativePath)
            var score = 0
            while score < parts.count && score < other.count
                    && parts[parts.count - 1 - score] == other[other.count - 1 - score] {
                score += 1
            }
            if score > bestScore {
                best = track
                bestScore = score
            }
        }
        // File name plus at least its folder: a match. File name only: just when it is unique.
        if bestScore >= 2 { return best }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// Path pieces for comparing: lower case, Unicode normalised (a Mac may write "ガ" as two characters),
    /// either kind of slash.
    private static func matchComponents(_ path: String) -> [String] {
        path.precomposedStringWithCanonicalMapping.lowercased()
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map(String.init)
            .filter { $0 != "." && $0 != ".." }
    }

    private static func unicodeTags(_ track: Track) -> Track {
        var t = track
        t.title = Myanmar.fixed(t.title)
        t.artist = Myanmar.fixed(t.artist)
        t.album = Myanmar.fixed(t.album)
        t.albumArtist = Myanmar.fixed(t.albumArtist)
        t.composer = Myanmar.fixed(t.composer)
        t.genre = Myanmar.fixed(t.genre)
        t.rebuildSearchKey()
        return t
    }

    /// Tracks a CUE sheet cut out of the given audio file, in order.
    func cueTracks(forAudioFile path: String) -> [Track] {
        tracks.filter { $0.audioPath == path }.sorted { ($0.trackNumber ?? 0) < ($1.trackNumber ?? 0) }
    }

    /// Deletes a file or folder from the app's own Documents folder (never deletes external linked Mac folders on disk).
    func delete(relativePath: String) {
        guard !relativePath.hasPrefix("ext:") else { return }
        let url = LibraryStore.musicRoot.appendingPathComponent(relativePath)
        try? FileManager.default.removeItem(at: url)
        rescan()
    }

    private func apply(_ scanned: [Track]) {
        // Burmese tags typed in Zawgyi are shown in Unicode. Only the app's copy changes, never the files.
        allTracks = scanned.map(LibraryStore.unicodeTags)
        applyVisible()
    }

    /// A cover was added or removed in the app: shows it everywhere, without scanning the files again.
    func coversChanged() {
        applyVisible()
    }

    /// The visible songs: `allTracks` with the user's own covers over their artwork.
    static func withOwnCovers(_ tracks: [Track], covers: [String: String]) -> [Track] {
        guard !covers.isEmpty else { return tracks }
        return tracks.map { track in
            guard let key = covers[CoverStore.ownerKey(for: track)] else { return track }
            var t = track
            t.artworkKey = key
            return t
        }
    }

    private func applyVisible() {
        nameIndex = nil
        let list = LibraryStore.withOwnCovers(allTracks.filter { $0.hiddenByCue != true },
                                              covers: covers.allArtworkKeys())
        tracks = list.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
        tracksByPath = Dictionary(list.map { ($0.relativePath, $0) }, uniquingKeysWith: { a, _ in a })

        var byAlbum: [String: [Track]] = [:]
        for t in list {
            let key = t.displayAlbumArtist.lowercased() + "\u{1F}" + t.displayAlbum.lowercased()
            byAlbum[key, default: []].append(t)
        }
        albums = byAlbum.map { key, items in
            let sorted = items.sorted {
                let a = ($0.discNumber ?? 1, $0.trackNumber ?? Int.max)
                let b = ($1.discNumber ?? 1, $1.trackNumber ?? Int.max)
                if a != b { return a < b }
                return $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending
            }
            return Album(id: key, title: sorted[0].displayAlbum, artist: sorted[0].displayAlbumArtist, tracks: sorted)
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

        var byArtist: [String: [Album]] = [:]
        for a in albums { byArtist[a.artist, default: []].append(a) }
        artists = byArtist.map { name, albums in
            Artist(name: name, albums: albums.sorted { ($0.year ?? "") < ($1.year ?? "") })
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if indexesSpotlight { SpotlightIndex.shared.update(tracks: tracks, albums: albums) }
    }

    /// The album a Spotlight result or Siri names.
    func album(id: String) -> Album? { albums.first { $0.id == id } }

    private func save() {
        let list = allTracks
        Task.detached(priority: .background) {
            if let data = try? JSONEncoder().encode(list) {
                SafeAtomicWriter.write(data, to: LibraryStore.cacheURL, label: "library index", allowEmpty: true)
            }
        }
    }
}

/// Reads tags and audio properties off the main thread (scans both local Documents and linked external folders).
enum LibraryScanner {
    static func scan(previous: [String: Track], progress: @escaping (Int, Int) -> Void) async -> [Track] {
        let exts = LibraryStore.supportedExtensions
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var candidates: [(URL, String, Int64, Date)] = []
        var cueFiles: [(URL, String)] = []

        var roots: [(prefix: String, rootURL: URL)] = [("", LibraryStore.musicRoot)]
        for ext in ExternalFolderStore.shared.activeRootURLs() {
            roots.append(("ext:\(ext.id.uuidString)/", ext.url))
        }

        for (prefix, root) in roots {
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            let rootPath = root.standardizedFileURL.path
            while let url = enumerator.nextObject() as? URL {
                let ext = url.pathExtension.lowercased()
                var sub = url.standardizedFileURL.path
                if sub.hasPrefix(rootPath) { sub = String(sub.dropFirst(rootPath.count)) }
                if sub.hasPrefix("/") { sub.removeFirst() }
                if prefix.isEmpty && sub.hasPrefix("Inbox/") { continue }
                let rel = prefix + sub
                if ext == "cue" {
                    cueFiles.append((url, rel))
                    continue
                }
                guard exts.contains(ext) else { continue }
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
                candidates.append((url, rel, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast))
            }
        }

        var result: [Track] = []
        result.reserveCapacity(candidates.count)
        var folderArtCache: [String: String?] = [:]
        for (i, (url, rel, size, date)) in candidates.enumerated() {
            if i % 25 == 0 { progress(i, candidates.count) }
            // Re-read unchanged WAVs once if they were cached before DTS detection existed (dtsCodec nil).
            if let old = previous[rel], old.fileSize == size, old.modified == date, !(old.isWAV && old.dtsCodec == nil) {
                result.append(old)
                continue
            }
            if let t = readTrack(url: url, relativePath: rel, size: size, modified: date, folderArtCache: &folderArtCache) {
                result.append(t)
            }
            if Task.isCancelled { break }
        }
        progress(candidates.count, candidates.count)
        return applyCueSheets(cueFiles, to: result)
    }

    /// Splits album files that have a CUE sheet into virtual tracks. The album file itself stays in the
    /// list (so the cache keeps it) but is marked `hiddenByCue`.
    static func applyCueSheets(_ cues: [(URL, String)], to tracks: [Track]) -> [Track] {
        var list = tracks.filter { !$0.isCueTrack }.map { orig -> Track in var t = orig; t.hiddenByCue = nil; return t }
        guard !cues.isEmpty else { return list }
        var index: [String: Int] = [:]
        for (i, t) in list.enumerated() { index[t.relativePath.lowercased()] = i }

        for (url, cueRel) in cues {
            guard let sheet = CueSheet.load(url: url) else { continue }
            let folder = (cueRel as NSString).deletingLastPathComponent
            let cueBase = ((cueRel as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()

            /// The audio file a FILE line names. Rippers often write "album.wav" for what is now album.flac,
            /// so also accept the same base name with any audio extension.
            func baseIndex(for fileName: String) -> Int? {
                let name = (fileName.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
                let direct = (folder.isEmpty ? name : folder + "/" + name).lowercased()
                if let i = index[direct] { return i }
                let wanted = (name as NSString).deletingPathExtension.lowercased()
                for base in [wanted, cueBase] {
                    if let i = list.indices.first(where: { j in
                        let t = list[j]
                        return t.folderPath.lowercased() == folder.lowercased()
                            && (t.fileName as NSString).deletingPathExtension.lowercased() == base
                    }) { return i }
                }
                return nil
            }

            var newTracks: [Track] = []
            var hide: Set<Int> = []
            let entries = sheet.entries
            for (k, e) in entries.enumerated() {
                guard let bi = baseIndex(for: e.fileName) else { continue }
                let base = list[bi]
                var end: Double? = nil
                if k + 1 < entries.count, entries[k + 1].fileName == e.fileName { end = entries[k + 1].start }
                let duration = (end ?? base.duration) - e.start
                guard duration > 0.05 else { continue }
                var t = base
                t.relativePath = cueRel + "#" + String(format: "%02d", e.number)
                t.audioPath = base.relativePath
                t.cueStart = e.start
                t.cueEnd = end
                t.hiddenByCue = nil
                t.duration = duration
                t.title = e.title ?? base.title
                t.artist = e.performer ?? sheet.performer ?? base.artist
                t.albumArtist = sheet.performer ?? base.albumArtist
                t.album = sheet.title ?? base.album
                t.year = sheet.date ?? base.year
                t.genre = sheet.genre ?? base.genre
                t.trackNumber = e.number
                // Replay gain of a whole-album file is an album value.
                t.rgTrackGain = base.rgAlbumGain ?? base.rgTrackGain
                t.rgTrackPeak = base.rgAlbumPeak ?? base.rgTrackPeak
                newTracks.append(t)
                hide.insert(bi)
            }
            // Only split when the sheet made sense (at least two tracks, or one shorter than the file).
            guard !newTracks.isEmpty else { continue }
            for i in hide { list[i].hiddenByCue = true }
            list.append(contentsOf: newTracks)
        }
        return list
    }

    /// A DTS CD WAV's header says "16-bit stereo PCM"; ask the DTS decoder for the real stream instead.
    static func applyDTSProbe(to track: inout Track, url: URL) {
        guard CompressedWAVCheck.isDTS(url), let dts = try? DTSPCMSource(url: url) else {
            track.dtsCodec = ""
            return
        }
        track.dtsCodec = dts.decodedCodec ?? "DTS"
        track.channels = Int(dts.format.channelCount)
        track.sampleRate = dts.format.sampleRate
        track.bitDepth = nil
        if dts.length > 0 { track.duration = Double(dts.length) / dts.format.sampleRate }
    }

    static func readTrack(url: URL, relativePath: String, size: Int64, modified: Date,
                          folderArtCache: inout [String: String?]) -> Track? {
        var track = Track(relativePath: relativePath, fileSize: size, modified: modified,
                          duration: 0, sampleRate: 0, channels: 2, formatName: url.pathExtension.uppercased())
        if let file = try? AudioFile(readingPropertiesAndMetadataFrom: url) {
            let p = file.properties
            let m = file.metadata
            track.duration = p.duration ?? 0
            track.sampleRate = p.sampleRate ?? 0
            track.bitDepth = p.bitDepth.flatMap { $0 > 0 ? $0 : nil }
            track.channels = Int(p.channelCount ?? 2)
            track.formatName = p.formatName ?? track.formatName
            track.bitrate = p.bitrate
            track.title = m.title
            track.artist = m.artist
            track.album = m.albumTitle
            track.albumArtist = m.albumArtist
            track.genre = m.genre
            track.year = m.releaseDate
            track.trackNumber = m.trackNumber
            track.discNumber = m.discNumber
            track.composer = m.composer
            track.rgTrackGain = m.replayGainTrackGain
            track.rgTrackPeak = m.replayGainTrackPeak
            track.rgAlbumGain = m.replayGainAlbumGain
            track.rgAlbumPeak = m.replayGainAlbumPeak
            let pictures = m.attachedPictures
            let front = pictures.first(where: { $0.type == .frontCover }) ?? pictures.first
            if let front {
                track.artworkKey = ArtworkStore.shared.store(embedded: front.imageData)
            }
        } else if let decoder = try? AudioDecoder(url: url), (try? decoder.open()) != nil {
            // Tags unreadable: at least get the audio format.
            let f = decoder.sourceFormat
            track.sampleRate = f.sampleRate
            track.channels = Int(f.channelCount)
            if decoder.length > 0, f.sampleRate > 0 { track.duration = Double(decoder.length) / decoder.processingFormat.sampleRate }
        } else if let dsd = try? DSDDecoder(url: url), (try? dsd.open()) != nil {
            // DSF/DFF with unreadable tags: AudioDecoder can't open DSD, so ask the DSD decoder.
            let f = dsd.processingFormat
            track.sampleRate = f.sampleRate
            track.channels = Int(f.channelCount)
            // 1 bit per sample per channel; a size-based estimate is close enough for a tagless file.
            if f.sampleRate > 0 && f.channelCount > 0 {
                track.duration = Double(size) * 8 / (f.sampleRate * Double(f.channelCount))
            }
        } else {
            return nil
        }
        if track.isWAV { applyDTSProbe(to: &track, url: url) }

        if track.artworkKey == nil {
            let folder = (relativePath as NSString).deletingLastPathComponent
            if let cached = folderArtCache[folder] {
                track.artworkKey = cached
            } else {
                let key = findFolderArt(folder: folder)
                folderArtCache[folder] = key
                track.artworkKey = key
            }
        }
        return track
    }

    private static func findFolderArt(folder: String) -> String? {
        let dir: URL
        if let extDir = ExternalFolderStore.shared.resolveExtPath(folder) {
            dir = extDir
        } else {
            dir = LibraryStore.musicRoot.appendingPathComponent(folder, isDirectory: true)
        }
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        let images = items.filter { ArtworkStore.imageExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
        let preferred = images.first { name in
            let base = (name as NSString).deletingPathExtension.lowercased()
            return ArtworkStore.folderImageNames.contains { base.hasPrefix($0) }
        } ?? images.first
        guard let preferred else { return nil }
        return "file:" + (folder.isEmpty ? preferred : folder + "/" + preferred)
    }
}

/// Only mutated on the main thread; background work hands results back to main.
extension LibraryStore: @unchecked Sendable {}

/// Songs and albums in Spotlight, with title, artist, album and a small cover. Only what changed is sent, in batches,
/// off the main thread; songs that are gone are taken out. Songs streamed from another device are never in the library,
/// and never indexed. Settings > Show Songs in Spotlight off removes everything.
final class SpotlightIndex: @unchecked Sendable {
    static let shared = SpotlightIndex(directory: AppFolder.support)

    static let domain = "app.hiresplayer.library"
    static let songPrefix = "song:"
    static let albumPrefix = "album:"
    static let batchSize = 200

    /// One searchable thing. `signature` changes when anything shown in Spotlight changes.
    struct Item: Sendable, Equatable {
        var id: String
        var title: String
        var artist: String
        var album: String?
        var artworkKey: String?
        var isAlbum: Bool

        var signature: String { [title, artist, album ?? "", artworkKey ?? "", isAlbum ? "a" : "s"].joined(separator: "\u{1F}") }
    }

    static func items(tracks: [Track], albums: [Album]) -> [Item] {
        var items = tracks.filter { !$0.relativePath.hasPrefix(Track.directStreamPrefix) }.map {
            Item(id: songPrefix + $0.relativePath, title: $0.displayTitle, artist: $0.displayArtist, album: $0.displayAlbum,
                 artworkKey: $0.artworkKey, isAlbum: false)
        }
        items += albums.filter { album in album.tracks.contains { !$0.relativePath.hasPrefix(Track.directStreamPrefix) } }.map {
            Item(id: albumPrefix + $0.id, title: $0.title, artist: $0.artist, album: nil, artworkKey: $0.artworkKey, isAlbum: true)
        }
        return items
    }

    /// What to send and what to take out, from what Spotlight has (`indexed`: id → signature).
    static func plan(_ wanted: [Item], indexed: [String: String]) -> (send: [Item], remove: [String]) {
        let ids = Set(wanted.map(\.id))
        return (wanted.filter { indexed[$0.id] != $0.signature }, indexed.keys.filter { !ids.contains($0) }.sorted())
    }

    private let stateURL: URL
    private let lock = NSLock()
    /// The newest wish: nil items means take everything out.
    private var pending: (items: [Item]?, token: Int)?
    private var running = false
    private var token = 0

    init(directory: URL) {
        stateURL = directory.appendingPathComponent("spotlight-index.json")
    }

    /// Main thread. Cheap: the work happens later, on a background task, and only the newest wish is done.
    func update(tracks: [Track], albums: [Album]) {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        submit(AppSettings.shared.showInSpotlight ? Self.items(tracks: tracks, albums: albums) : nil)
    }

    func submit(_ items: [Item]?) {
        lock.lock()
        token += 1
        pending = (items, token)
        let start = !running
        running = true
        lock.unlock()
        guard start else { return }
        Task.detached(priority: .utility) { [self] in await drain() }
    }

    private func next() -> (items: [Item]?, token: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard let wish = pending else {
            running = false
            return nil
        }
        pending = nil
        return wish
    }

    private func isCurrent(_ wish: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pending == nil && token == wish
    }

    private func drain() async {
        while let wish = next() {
            await apply(wish.items, wish: wish.token)
        }
    }

    private func loadState() -> [String: String] {
        (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    private func saveState(_ state: [String: String]) {
        if let data = try? JSONEncoder().encode(state) {
            SafeAtomicWriter.write(data, to: stateURL, label: "Spotlight list", allowEmpty: true)
        }
    }

    private func apply(_ items: [Item]?, wish: Int) async {
        let index = CSSearchableIndex.default()
        guard let items else {
            try? await index.deleteSearchableItems(withDomainIdentifiers: [Self.domain])
            try? FileManager.default.removeItem(at: stateURL)
            return
        }
        var state = loadState()
        let (send, remove) = Self.plan(items, indexed: state)
        for start in stride(from: 0, to: remove.count, by: Self.batchSize) {
            let ids = Array(remove[start..<min(start + Self.batchSize, remove.count)])
            guard (try? await index.deleteSearchableItems(withIdentifiers: ids)) != nil else { return }
            ids.forEach { state[$0] = nil }
            saveState(state)
        }
        for start in stride(from: 0, to: send.count, by: Self.batchSize) {
            // A newer wish came in (another scan, the setting turned off): start again from that.
            guard isCurrent(wish) else { return }
            let batch = Array(send[start..<min(start + Self.batchSize, send.count)])
            let searchable = batch.map(Self.searchableItem)
            guard (try? await index.indexSearchableItems(searchable)) != nil else { return }
            batch.forEach { state[$0.id] = $0.signature }
            saveState(state)
        }
    }

    private static func searchableItem(_ item: Item) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: item.isAlbum ? .folder : .audio)
        attributes.title = item.title
        attributes.artist = item.artist
        attributes.album = item.album ?? item.title
        attributes.contentDescription = item.isAlbum ? "Album · \(item.artist)" : [item.artist, item.album].compactMap { $0 }.joined(separator: " · ")
        if let key = item.artworkKey, let image = ArtworkStore.shared.image(for: key, maxPixels: 180) {
            attributes.thumbnailData = image.jpegData(compressionQuality: 0.75)
        }
        let searchable = CSSearchableItem(uniqueIdentifier: item.id, domainIdentifier: domain, attributeSet: attributes)
        searchable.expirationDate = .distantFuture
        return searchable
    }
}
