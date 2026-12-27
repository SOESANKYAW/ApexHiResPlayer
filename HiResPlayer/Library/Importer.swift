import CryptoKit
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Copies music picked in the Files app (On My iPhone, iCloud Drive, Google Drive, Dropbox, OneDrive,
/// a USB drive, a NAS over SMB...) into the app, so it plays offline.
enum Importer {
    struct Result {
        var copied = 0
        var skipped = 0
        /// Lyrics, covers, CUE sheets... picked on their own.
        var extras = 0
        /// Files of a type the app doesn't use. Not copied.
        var unsupported = 0
        var failed: [String] = []
    }

    static let importedFilesFolder = "Imported"

    /// - Parameter progress: called with (files done, files found so far, current file name).
    static func importItems(_ urls: [URL], progress: @escaping (Int, Int, String) -> Void) -> Result {
        var result = Result()
        var done = 0
        let fm = FileManager.default
        let audioExts = LibraryStore.supportedExtensions
        // .lrc: synced lyrics next to the songs.
        let keepExts = audioExts.union(ArtworkStore.imageExtensions).union(["cue", "log", "pdf", "txt", "lrc"])

        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            var isDir: ObjCBool = false
            _ = coordinatedExists(url, isDirectory: &isDir)

            if isDir.boolValue {
                // Keep the folder structure: Documents/<Folder name>/...
                let destRoot = uniqueURL(LibraryStore.musicRoot.appendingPathComponent(url.lastPathComponent, isDirectory: true),
                                         mergeDirectories: true)
                let files = listFiles(in: url)
                for (file, relative) in files {
                    let ext = file.pathExtension.lowercased()
                    guard keepExts.contains(ext) else { continue }
                    progress(done, files.count, file.lastPathComponent)
                    let dest = destRoot.appendingPathComponent(relative)
                    if fm.fileExists(atPath: dest.path) {
                        result.skipped += 1
                    } else if copy(file, to: dest) {
                        if audioExts.contains(ext) { result.copied += 1 }
                    } else {
                        result.failed.append(relative)
                    }
                    done += 1
                }
            } else {
                progress(done, urls.count, url.lastPathComponent)
                let ext = url.pathExtension.lowercased()
                guard keepExts.contains(ext) else {
                    result.unsupported += 1
                    done += 1
                    continue
                }
                let folder = LibraryStore.musicRoot.appendingPathComponent(importedFilesFolder, isDirectory: true)
                let dest = folder.appendingPathComponent(url.lastPathComponent)
                if fm.fileExists(atPath: dest.path) {
                    result.skipped += 1
                } else if copy(url, to: dest) {
                    if audioExts.contains(ext) { result.copied += 1 } else { result.extras += 1 }
                } else {
                    result.failed.append(url.lastPathComponent)
                }
                done += 1
            }
        }
        cleanInbox()
        return result
    }

    /// Files opened in this app from another app ("Open in Apex Hi-Res Player").
    static func importOpenedURL(_ url: URL) -> Result {
        importItems([url]) { _, _, _ in }
    }

    // MARK: Helpers

    /// Lists files recursively. Cloud placeholders (".name.icloud") are reported under their real name
    /// and downloaded on demand by the coordinated copy.
    private static func listFiles(in folder: URL) -> [(URL, String)] {
        var out: [(URL, String)] = []
        let fm = FileManager.default
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: [.withoutChanges], error: &coordError) { dir in
            guard let e = fm.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return }
            let base = dir.standardizedFileURL.path
            while let item = e.nextObject() as? URL {
                if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
                var name = item.lastPathComponent
                var fileURL = item
                if name.hasPrefix(".") && name.hasSuffix(".icloud") {
                    name = String(name.dropFirst().dropLast(".icloud".count))
                    fileURL = item.deletingLastPathComponent().appendingPathComponent(name)
                    try? fm.startDownloadingUbiquitousItem(at: fileURL)
                } else if name.hasPrefix(".") {
                    continue
                }
                var rel = fileURL.standardizedFileURL.path
                if rel.hasPrefix(base) { rel = String(rel.dropFirst(base.count)) }
                if rel.hasPrefix("/") { rel.removeFirst() }
                out.append((fileURL, rel))
            }
        }
        return out
    }

    private static func coordinatedExists(_ url: URL, isDirectory: inout ObjCBool) -> Bool {
        var exists = false
        var dir: ObjCBool = false
        var err: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [.immediatelyAvailableMetadataOnly], error: &err) { u in
            exists = FileManager.default.fileExists(atPath: u.path, isDirectory: &dir)
        }
        if !exists {
            exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &dir)
        }
        isDirectory = dir
        return exists
    }

    /// Coordinated read makes iCloud Drive and other providers download the file first.
    private static func copy(_ source: URL, to dest: URL) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        var ok = false
        var err: NSError?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &err) { readURL in
            do {
                try fm.copyItem(at: readURL, to: dest)
                ok = true
            } catch {
                print("Import copy failed: \(error)")
            }
        }
        if let err { print("Coordination failed: \(err)") }
        return ok
    }

    private static func uniqueURL(_ url: URL, mergeDirectories: Bool) -> URL {
        // Re-importing the same folder merges into it (already copied files are skipped).
        if mergeDirectories { return url }
        var candidate = url
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let base = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension
            candidate = url.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }

    private static func cleanInbox() {
        let inbox = LibraryStore.musicRoot.appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.removeItem(at: inbox)
    }
}

// MARK: - One backup file

/// Everything you made in the app, in one file: playlists, favourites, play counts, your covers, pasted and picked
/// lyrics, EQ profiles and settings. No music and nothing that can be downloaded again.
///
/// It is one property list, not a ZIP: nothing in it is unpacked to a path the file chooses.
struct LibraryBackup: Codable {
    static let fileExtension = "hiresbackup"
    static let currentVersion = 1
    static let maxFileBytes = 600 * 1024 * 1024
    static let contentType = UTType("app.hiresplayer.backup") ?? UTType(filenameExtension: fileExtension) ?? .data

    /// What a song looks like, to find it on a device where its path is different.
    struct Song: Codable, Hashable {
        var fileName: String
        var fileSize: Int64
        var title: String?
        var artist: String?
        var album: String?
        var albumArtist: String?
        var trackNumber: Int?
        var duration: Double

        init(_ track: Track) {
            // For a CUE track this is "album.cue#03": the sheet and the number in it.
            fileName = (track.relativePath as NSString).lastPathComponent
            fileSize = track.fileSize
            title = track.title
            artist = track.artist
            album = track.album
            albumArtist = track.albumArtist
            trackNumber = track.trackNumber
            duration = track.duration
        }
    }

    struct Picture: Codable {
        var jpeg: Data
        var date: Date
    }

    struct Text: Codable {
        /// The song's path on the device the backup came from; nil when that song wasn't in the library then.
        var path: String?
        var text: String
        var date: Date
    }

    var version = LibraryBackup.currentVersion
    var created: Date
    var build: String
    /// "iPhone", "iPad" or "Mac".
    var device: String
    /// By path: every song named below that was in the library.
    var songs: [String: Song] = [:]
    var playlists: [Playlist] = []
    var favourites: [String] = []
    var plays: [String: PlayStats.Entry] = [:]
    /// Listening time (Build 25). Nil in older backups, which still open.
    var listening: ListeningTime.Days?
    /// Cover owner (an album, or "song:<path>") -> picture.
    var covers: [String: String] = [:]
    var pictures: [String: Picture] = [:]
    /// By the song's lyrics key (a hash of its path).
    var pasted: [String: Text] = [:]
    var picked: [String: Text] = [:]
    /// Songs whose online lyrics were removed by hand (text is empty).
    var lyricsOff: [String: Text] = [:]
    var eqProfiles: [EQProfile] = []
    /// The settings as a property list.
    var settings: Data?

    enum Problem: LocalizedError {
        case unreadable, tooNew, tooBig, noSafetyCopy

        var errorDescription: String? {
            switch self {
            case .unreadable: return "This isn't a Apex Hi-Res Player backup, or the file is damaged."
            case .tooNew: return "This backup was made by a newer version of the app. Update the app here first."
            case .tooBig: return "This file is too big to be a Apex Hi-Res Player backup."
            case .noSafetyCopy: return "Couldn't save a copy of what is here now, so nothing was restored. Free some storage and try again."
            }
        }
    }

    var lyricsCount: Int { pasted.count + picked.count }

    static func isBackup(_ url: URL) -> Bool { url.pathExtension.lowercased() == fileExtension }

    static var thisDevice: String {
        #if targetEnvironment(macCatalyst)
        return "Mac"
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }
}

/// The stores a backup is made from and restored into. Tests give their own, in a temporary folder.
struct BackupStores {
    var root: URL
    var playlists: PlaylistStore
    var favourites: FavouritesStore
    var stats: PlayStats
    var covers: CoverStore
    var listening: ListeningTime

    var pastedFolder: URL { root.appendingPathComponent("Pasted Lyrics", isDirectory: true) }
    var onlineFolder: URL { root.appendingPathComponent("Lyrics Cache", isDirectory: true) }

    static func app(playlists: PlaylistStore) -> BackupStores {
        BackupStores(root: AppFolder.support, playlists: playlists, favourites: .shared, stats: .shared, covers: .shared,
                     listening: .shared)
    }
}

// MARK: Making a backup

extension LibraryBackup {
    /// Reads files, so call it off the main thread with values taken on it.
    struct Source {
        var stores: BackupStores
        var playlists: [Playlist]
        var favourites: [String]
        var plays: [String: PlayStats.Entry]
        var listening: ListeningTime.Days
        var tracks: [Track]
        var eqProfiles: [EQProfile]
        var settings: [String: Any]
        var device: String

        /// Main thread.
        init(stores: BackupStores, tracks: [Track], eqProfiles: [EQProfile], settings: [String: Any]) {
            self.stores = stores
            playlists = stores.playlists.playlists
            favourites = stores.favourites.paths
            plays = stores.stats.entries
            listening = stores.listening.days
            self.tracks = tracks
            self.eqProfiles = eqProfiles
            self.settings = settings
            device = LibraryBackup.thisDevice
        }
    }

    init(from source: Source) {
        created = Date()
        build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        device = source.device
        playlists = source.playlists
        favourites = source.favourites
        plays = source.plays
        listening = source.listening.isEmpty ? nil : source.listening
        eqProfiles = source.eqProfiles
        settings = try? PropertyListSerialization.data(fromPropertyList: source.settings, format: .binary, options: 0)

        for (owner, hash) in source.stores.covers.savedMap() {
            if pictures[hash] == nil {
                let url = source.stores.covers.fileURL(hash: hash)
                guard let jpeg = try? Data(contentsOf: url) else { continue }
                pictures[hash] = Picture(jpeg: jpeg, date: Self.date(of: url))
            }
            covers[owner] = hash
        }

        let pathOfKey = Dictionary(source.tracks.map { (OnlineLyrics.cacheKey(for: $0), $0.relativePath) },
                                   uniquingKeysWith: { a, _ in a })
        func text(_ url: URL, key: String) -> Text? {
            guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { return nil }
            return Text(path: pathOfKey[key], text: text, date: Self.date(of: url))
        }
        for file in Self.files(in: source.stores.pastedFolder) where file.pathExtension == "lrc" {
            let key = file.deletingPathExtension().lastPathComponent
            pasted[key] = text(file, key: key)
        }
        for file in Self.files(in: source.stores.onlineFolder) {
            let key = file.deletingPathExtension().lastPathComponent
            switch file.pathExtension {
            case "picked": picked[key] = text(file.deletingPathExtension().appendingPathExtension("lrc"), key: key)
            case "off": lyricsOff[key] = Text(path: pathOfKey[key], text: "", date: Self.date(of: file))
            default: break
            }
        }

        var named = Set(favourites).union(plays.keys).union(playlists.flatMap(\.entries))
        named.formUnion(covers.keys.filter { $0.hasPrefix("song:") }.map { String($0.dropFirst(5)) })
        named.formUnion([pasted, picked, lyricsOff].flatMap { $0.values.compactMap(\.path) })
        named.formUnion(source.stores.listening.songPaths)
        for track in source.tracks where named.contains(track.relativePath) {
            songs[track.relativePath] = Song(track)
        }
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    /// "Apex Hi-Res Player iPhone 2026-12-24.hiresbackup" in a temporary folder.
    func write() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Backup", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd HH.mm"
        let url = folder.appendingPathComponent("Apex Hi-Res Player \(device) \(day.string(from: created)).\(Self.fileExtension)")
        try encoded().write(to: url, options: .atomic)
        return url
    }

    private static func files(in folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }

    static func date(of url: URL) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
    }
}

// MARK: Reading one

extension LibraryBackup {
    /// Opens a file picked in Files or sent with AirDrop. Off the main thread: it may have to download first.
    static func read(_ url: URL) throws -> LibraryBackup {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var result: Result<LibraryBackup, Error> = .failure(Problem.unreadable)
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            result = Result {
                let size = (try readURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size <= maxFileBytes else { throw Problem.tooBig }
                return try decode(Data(contentsOf: readURL))
            }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    /// Only what passes every check is kept: a hash that is used as a file name must be a hash, a picture must be the
    /// picture its hash names, and paths never point out of the music folder.
    static func decode(_ data: Data) throws -> LibraryBackup {
        struct Header: Codable { var version: Int }
        let decoder = PropertyListDecoder()
        guard let header = try? decoder.decode(Header.self, from: data) else { throw Problem.unreadable }
        guard header.version <= currentVersion else { throw Problem.tooNew }
        guard var backup = try? decoder.decode(LibraryBackup.self, from: data) else { throw Problem.unreadable }

        backup.pictures = backup.pictures.filter { hash, picture in
            isHash(hash) && picture.jpeg.count <= CoverStore.maxBytes && isJPEG(picture.jpeg)
                && SHA256.hash(data: picture.jpeg).map({ String(format: "%02x", $0) }).joined() == hash
        }
        backup.covers = backup.covers.filter { owner, hash in
            backup.pictures[hash] != nil && (!owner.hasPrefix("song:") || isSafePath(String(owner.dropFirst(5))))
        }
        func clean(_ texts: [String: Text]) -> [String: Text] {
            texts.filter { isHash($0.key) && $0.value.text.utf8.count <= 2_000_000 && ($0.value.path.map(isSafePath) ?? true) }
        }
        backup.pasted = clean(backup.pasted)
        backup.picked = clean(backup.picked)
        backup.lyricsOff = clean(backup.lyricsOff)
        backup.songs = backup.songs.filter { isSafePath($0.key) }
        backup.favourites = backup.favourites.filter(isSafePath)
        backup.plays = backup.plays.filter { isSafePath($0.key) && $0.value.count >= 0 }
        backup.listening = backup.listening?.compactMapValues { byDay in
            let days = byDay.filter { isDay($0.key) }.mapValues { songs in
                songs.filter { isSafePath($0.key) && $0.value.seconds.isFinite && $0.value.seconds >= 0 && $0.value.plays >= 0 }
            }.filter { !$0.value.isEmpty }
            return days.isEmpty ? nil : days
        }
        backup.playlists = backup.playlists.map {
            var playlist = $0
            playlist.entries = playlist.entries.filter(isSafePath)
            return playlist
        }
        return backup
    }

    /// "2026-12-24".
    private static func isDay(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        return text.utf8.count == 10 && parts.map(\.count) == [4, 2, 2] && parts.allSatisfy { $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }

    private static func isHash(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func isSafePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.hasPrefix(Track.directStreamPrefix)
            && !path.split(separator: "/").contains("..")
    }

    private static func isJPEG(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else { return false }
        return CGImageSourceGetType(source) as String? == UTType.jpeg.identifier
    }
}

// MARK: Finding the same song on another device

/// On the iPhone a song is "Album/01.flac"; on a Mac the same file is "ext:<folder>/Artist/Album/01.flac".
/// Same path first, then the same file name and size, then the same tags and length, then a playlist-style match.
struct SongMatcher {
    private let library: LibraryStore
    private var byFile: [String: [Track]] = [:]
    private var byTags: [String: [Track]] = [:]

    init(library: LibraryStore) {
        self.library = library
        for track in library.tracks {
            let song = LibraryBackup.Song(track)
            byFile[Self.fileKey(song), default: []].append(track)
            if let key = Self.tagKey(song) { byTags[key, default: []].append(track) }
        }
    }

    func track(for path: String, song: LibraryBackup.Song?) -> Track? {
        guard let song else { return library.findTrack(matching: path) }
        // The same path, unless it is plainly another song (another size and another title).
        if let track = library.track(atRelativePath: path),
           track.fileSize == song.fileSize || Self.same(track.title, song.title) { return track }
        if let copies = byFile[Self.fileKey(song)] {
            return copies.first { Self.tagKey(LibraryBackup.Song($0)) == Self.tagKey(song) } ?? copies.first
        }
        if let key = Self.tagKey(song) {
            let versions = (byTags[key] ?? []).filter {
                abs($0.duration - song.duration) <= 2
                    && ($0.trackNumber == nil || song.trackNumber == nil || $0.trackNumber == song.trackNumber)
            }
            if versions.count == 1 { return versions[0] }
        }
        // A file whose tags were edited (another size): the same name in the same folder, and not another title.
        guard let track = library.findTrack(matching: path), Self.same(track.title, song.title) else { return nil }
        return track
    }

    private static func normal(_ text: String?) -> String {
        (text ?? "").precomposedStringWithCanonicalMapping.lowercased().trimmingCharacters(in: .whitespaces)
    }

    private static func same(_ a: String?, _ b: String?) -> Bool { normal(a) == normal(b) }

    private static func fileKey(_ song: LibraryBackup.Song) -> String { normal(song.fileName) + "\u{1F}\(song.fileSize)" }

    private static func tagKey(_ song: LibraryBackup.Song) -> String? {
        guard !normal(song.title).isEmpty else { return nil }
        return [song.title, song.artist ?? song.albumArtist, song.album].map(normal).joined(separator: "\u{1F}")
    }
}

// MARK: Restoring

extension LibraryBackup {
    struct Report: Equatable {
        var playlists = 0
        var favourites = 0
        var plays = 0
        var covers = 0
        var lyrics = 0
        var eqProfiles = 0
        /// Songs named in the backup that aren't on this device. Their entries are kept, for when the files come.
        var missingSongs = 0
        /// Days of listening time of one song that changed.
        var listening = 0

        var isEmpty: Bool { playlists + favourites + plays + covers + lyrics + eqProfiles + listening == 0 }
    }

    /// Paths in the backup -> paths here. Songs that aren't here keep their old path.
    func pathMap(library: LibraryStore) -> (map: [String: String], missing: Int) {
        let matcher = SongMatcher(library: library)
        var named = Set(favourites).union(plays.keys).union(playlists.flatMap(\.entries)).union(songs.keys)
        named.formUnion(listening.map { Set($0.values.flatMap { $0.values.flatMap(\.keys) }) } ?? [])
        named.formUnion(covers.keys.filter { $0.hasPrefix("song:") }.map { String($0.dropFirst(5)) })
        var map: [String: String] = [:]
        var missing = 0
        for path in named {
            if let track = matcher.track(for: path, song: songs[path]) {
                map[path] = track.relativePath
            } else {
                missing += 1
            }
        }
        return (map, missing)
    }

    /// Adds the backup to what is here. Nothing here is deleted: playlists come in beside yours, and where both sides
    /// have a cover or lyrics for the same song, the newer one stays. A copy of everything is kept first
    /// (`RestoreUndo`); without it nothing is restored. Main thread.
    func restore(into stores: BackupStores, library: LibraryStore, settings app: AppSettings?,
                 includeSettings: Bool) throws -> Report {
        guard RestoreUndo.keep(stores: stores, settings: includeSettings ? app : nil) else { throw Problem.noSafetyCopy }
        var report = Report()
        let (map, missing) = pathMap(library: library)
        report.missingSongs = missing
        func here(_ path: String) -> String { map[path] ?? path }
        // A song that moved since may still be listed here under its old path: that is the same entry, not a new one.
        func listed(_ path: String, _ isListed: (String) -> Bool) -> String {
            library.track(atRelativePath: path) == nil && isListed(path) ? path : here(path)
        }

        let present = stores.playlists.playlists.map { (name: $0.name, entries: $0.entries.map(here)) }
        report.playlists = stores.playlists.merge(playlists.compactMap { item in
            var playlist = item
            playlist.entries = item.entries.map(here)
            return present.contains { $0.name == playlist.name && $0.entries == playlist.entries } ? nil : playlist
        })
        let favouritesHere = Set(stores.favourites.paths)
        report.favourites = stores.favourites.merge(favourites.map { listed($0, favouritesHere.contains) })
        let playsHere = stores.stats.entries
        report.plays = stores.stats.merge(Dictionary(plays.map { entry in
            (listed(entry.key) { playsHere[$0] != nil }, entry.value)
        }) { a, b in
            PlayStats.Entry(count: max(a.count, b.count), last: max(a.last, b.last))
        })
        if let listening {
            let songsHere = stores.listening.songPaths
            report.listening = stores.listening.merge(listening.mapValues { byDay in
                byDay.mapValues { songs in
                    Dictionary(songs.map { (listed($0.key, songsHere.contains), $0.value) }) { a, b in
                        ListeningTime.Bucket(seconds: max(a.seconds, b.seconds), plays: max(a.plays, b.plays))
                    }
                }
            })
        }

        for (hash, picture) in pictures {
            let url = stores.covers.fileURL(hash: hash)
            guard !FileManager.default.fileExists(atPath: url.path) else { continue }
            if SafeAtomicWriter.write(picture.jpeg, to: url, label: "cover picture") { Self.setDate(picture.date, of: url) }
        }
        let owners = Dictionary(covers.map { owner, hash in
            (owner.hasPrefix("song:") ? "song:" + here(String(owner.dropFirst(5))) : owner, hash)
        }, uniquingKeysWith: { a, _ in a })
        report.covers = stores.covers.merge(owners) { old, new in
            (pictures[new]?.date ?? .distantPast) > Self.date(of: stores.covers.fileURL(hash: old))
        }

        func file(_ key: String, _ text: Text, _ folder: URL, _ ext: String) -> URL {
            let own = text.path.flatMap { map[$0] }.map(OnlineLyrics.cacheKey(forPath:)) ?? key
            return folder.appendingPathComponent(own + "." + ext)
        }
        func write(_ text: Text, to url: URL) -> Bool {
            if let old = try? Data(contentsOf: url) {
                guard text.date > Self.date(of: url), old != Data(text.text.utf8) else { return false }
            }
            guard SafeAtomicWriter.write(Data(text.text.utf8), to: url, label: "lyrics", allowEmpty: true) else { return false }
            Self.setDate(text.date, of: url)
            return true
        }
        for (key, text) in pasted where write(text, to: file(key, text, stores.pastedFolder, "lrc")) {
            report.lyrics += 1
        }
        for (key, text) in picked {
            let url = file(key, text, stores.onlineFolder, "lrc")
            let marker = url.deletingPathExtension().appendingPathExtension("picked")
            let off = url.deletingPathExtension().appendingPathExtension("off")
            // Removed here by hand after that backup's choice was made: stays removed.
            if FileManager.default.fileExists(atPath: off.path), Self.date(of: off) >= text.date { continue }
            // Lyrics the automatic lookup found are not a choice: a picked version always goes over them.
            let isChoice = FileManager.default.fileExists(atPath: marker.path)
            if !isChoice { try? FileManager.default.removeItem(at: url) }
            if write(text, to: url) { report.lyrics += 1 }
            SafeAtomicWriter.write(Data(), to: marker, label: "picked lyrics marker", allowEmpty: true)
            try? FileManager.default.removeItem(at: off)
        }
        for (key, text) in lyricsOff {
            let marker = file(key, text, stores.onlineFolder, "off")
            let hasOwn = ["lrc", "picked"].contains {
                FileManager.default.fileExists(atPath: marker.deletingPathExtension().appendingPathExtension($0).path)
            }
            if !hasOwn, !FileManager.default.fileExists(atPath: marker.path),
               SafeAtomicWriter.write(Data(), to: marker, label: "lyrics opt-out marker", allowEmpty: true) {
                Self.setDate(text.date, of: marker)
            }
        }

        if let app, includeSettings {
            let known = Set(app.eqProfiles.map(\.id))
            let new = eqProfiles.filter { !known.contains($0.id) }
            if !new.isEmpty { app.eqProfiles += new }
            report.eqProfiles = new.count
            app.apply(backup: Self.dictionary(settings))
        }
        library.coversChanged()
        return report
    }

    static func dictionary(_ data: Data?) -> [String: Any] {
        guard let data else { return [:] }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] ?? [:]
    }

    private static func setDate(_ date: Date, of url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
}

/// The state just before the last restore: an exact copy of the app's own files, so Undo is exact too.
enum RestoreUndo {
    private static let items = ["playlists.json", "favourites.json", "play-stats.json", "listening-time.json", "Covers",
                                "Pasted Lyrics", "Lyrics Cache"]

    private static func folder(_ stores: BackupStores) -> URL {
        stores.root.appendingPathComponent("Before Restore", isDirectory: true)
    }

    private struct Extra: Codable {
        var date: Date
        var eqProfiles: [EQProfile]?
        var settings: Data?
    }

    /// When the last restore was, or nil when there is nothing to undo.
    static func date(_ stores: BackupStores) -> Date? { extra(stores)?.date }

    private static func extra(_ stores: BackupStores) -> Extra? {
        guard let data = try? Data(contentsOf: folder(stores).appendingPathComponent("extra.plist")) else { return nil }
        return try? PropertyListDecoder().decode(Extra.self, from: data)
    }

    static func keep(stores: BackupStores, settings: AppSettings?) -> Bool {
        stores.playlists.flush()
        stores.favourites.flush()
        stores.stats.flush()
        stores.listening.saveNow()
        stores.listening.flush()
        let fm = FileManager.default
        let folder = Self.folder(stores)
        let new = stores.root.appendingPathComponent("Before Restore.new", isDirectory: true)
        do {
            try? fm.removeItem(at: new)
            try fm.createDirectory(at: new, withIntermediateDirectories: true)
            for item in items {
                let from = stores.root.appendingPathComponent(item)
                if fm.fileExists(atPath: from.path) { try fm.copyItem(at: from, to: new.appendingPathComponent(item)) }
            }
            let extra = Extra(date: Date(), eqProfiles: settings?.eqProfiles,
                              settings: try settings.map {
                                  try PropertyListSerialization.data(fromPropertyList: $0.backupValues(), format: .binary, options: 0)
                              })
            // Written last: without it the copy doesn't count as complete.
            try PropertyListEncoder().encode(extra).write(to: new.appendingPathComponent("extra.plist"), options: .atomic)
            try? fm.removeItem(at: folder)
            try fm.moveItem(at: new, to: folder)
            return true
        } catch {
            try? fm.removeItem(at: new)
            return false
        }
    }

    /// Puts everything back as it was before the last restore. Main thread. False when it couldn't: then nothing changed.
    static func undo(stores: BackupStores, library: LibraryStore, settings: AppSettings?) -> Bool {
        guard let extra = Self.extra(stores) else { return false }
        stores.playlists.flush()
        stores.favourites.flush()
        stores.stats.flush()
        stores.listening.saveNow()
        stores.listening.flush()
        let fm = FileManager.default
        let folder = Self.folder(stores)
        let aside = stores.root.appendingPathComponent("Undo Restore", isDirectory: true)
        var moved: [String] = []
        do {
            try? fm.removeItem(at: aside)
            try fm.createDirectory(at: aside, withIntermediateDirectories: true)
            for item in items {
                let live = stores.root.appendingPathComponent(item)
                if fm.fileExists(atPath: live.path) { try fm.moveItem(at: live, to: aside.appendingPathComponent(item)) }
                moved.append(item)
                let kept = folder.appendingPathComponent(item)
                if fm.fileExists(atPath: kept.path) { try fm.copyItem(at: kept, to: live) }
            }
        } catch {
            for item in moved {
                let live = stores.root.appendingPathComponent(item)
                try? fm.removeItem(at: live)
                try? fm.moveItem(at: aside.appendingPathComponent(item), to: live)
            }
            return false
        }
        stores.playlists.reload()
        stores.favourites.reload()
        stores.stats.reload()
        stores.listening.reload()
        stores.covers.reload()
        if let settings {
            if let profiles = extra.eqProfiles { settings.eqProfiles = profiles }
            settings.apply(backup: LibraryBackup.dictionary(extra.settings))
        }
        library.coversChanged()
        try? fm.removeItem(at: folder)
        try? fm.removeItem(at: aside)
        return true
    }
}
