import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// A playlist you made. Entries point at songs by path, so they survive a rescan, and a song whose file
/// moved can still be found (see `LibraryStore.findTrack(matching:)`).
struct Playlist: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var created: Date
    /// Paths relative to Documents: "Album/01 Song.flac", or "Album/album.cue#03" for a CUE track.
    var entries: [String]
}

/// Your playlists, saved in Application Support/playlists.json next to the library cache.
@Observable
final class PlaylistStore {
    private(set) var playlists: [Playlist] = []

    /// Set by "New Playlist…" in any menu. The screen in front asks for a name (`NewPlaylistPrompt`).
    var newPlaylistRequest: NewPlaylistRequest?

    struct NewPlaylistRequest: Equatable {
        let id = UUID()
        var suggestedName: String
        var paths: [String]
    }

    private let saveQueue = DispatchQueue(label: "playlists.save", qos: .utility)

    private let fileURL: URL

    init(directory: URL = AppFolder.support) {
        fileURL = directory.appendingPathComponent("playlists.json")
        reload()
    }

    /// Reads the file again (after Undo Last Restore put the old one back).
    func reload() {
        saveQueue.sync {}
        guard let data = try? Data(contentsOf: fileURL),
              let saved = try? JSONDecoder().decode([Playlist].self, from: data) else {
            playlists = []
            return
        }
        playlists = saved
    }

    /// Waits until every change is on disk.
    func flush() { saveQueue.sync {} }

    /// Adds playlists from a backup and never changes one that is here: one that differs from the playlist of the
    /// same origin or name comes in beside it. The same backup twice adds nothing. Returns how many were added.
    @discardableResult
    func merge(_ incoming: [Playlist]) -> Int {
        var added = 0
        for item in incoming {
            let sameName = playlists.filter { $0.name == item.name || $0.name.hasPrefix(item.name + " (backup") }
            if sameName.contains(where: { $0.entries == item.entries }) { continue }
            var new = item
            if playlists.contains(where: { $0.id == item.id }) { new.id = UUID() }
            if !sameName.isEmpty {
                var name = item.name + " (backup)"
                var n = 2
                while playlists.contains(where: { $0.name == name }) {
                    name = item.name + " (backup \(n))"
                    n += 1
                }
                new.name = name
            }
            playlists.append(new)
            added += 1
        }
        if added > 0 { save() }
        return added
    }

    /// Sorted by name, for lists and menus.
    var byName: [Playlist] {
        playlists.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func playlist(_ id: UUID) -> Playlist? {
        playlists.first { $0.id == id }
    }

    func requestNewPlaylist(paths: [String] = [], suggestedName: String = "") {
        newPlaylistRequest = NewPlaylistRequest(suggestedName: suggestedName, paths: paths)
    }

    @discardableResult
    func create(name: String, paths: [String]) -> Playlist {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let playlist = Playlist(id: UUID(), name: trimmed.isEmpty ? "New Playlist" : trimmed,
                                created: Date(), entries: paths)
        playlists.append(playlist)
        save()
        return playlist
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update(id) { $0.name = trimmed }
    }

    func delete(_ id: UUID) {
        playlists.removeAll { $0.id == id }
        save()
    }

    func add(_ paths: [String], to id: UUID) {
        update(id) { $0.entries.append(contentsOf: paths) }
    }

    func removeEntries(at offsets: IndexSet, from id: UUID) {
        update(id) { $0.entries.remove(atOffsets: offsets) }
    }

    func moveEntries(from source: IndexSet, to destination: Int, in id: UUID) {
        update(id) { $0.entries.move(fromOffsets: source, toOffset: destination) }
    }

    private func update(_ id: UUID, _ change: (inout Playlist) -> Void) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        change(&playlists[index])
        save()
    }

    /// Written in order on one queue, so a quick run of edits can't leave an older version on disk.
    private func save() {
        let list = playlists
        let url = fileURL
        saveQueue.async {
            if let data = try? JSONEncoder().encode(list) {
                SafeAtomicWriter.write(data, to: url, label: "playlists", allowEmpty: true)
            }
        }
    }
}

/// How often each song was played, for Most Played. A play counts once a song has played for half its
/// length or 4 minutes, whichever comes first. Saved in Application Support/play-stats.json.
@Observable
final class PlayStats {
    static let shared = PlayStats()

    struct Entry: Codable, Hashable {
        var count: Int
        var last: Date
    }

    /// By track path (the same paths playlists use).
    private(set) var entries: [String: Entry] = [:]

    private let saveQueue = DispatchQueue(label: "playstats.save", qos: .utility)

    private let fileURL: URL

    init(directory: URL = AppFolder.support) {
        fileURL = directory.appendingPathComponent("play-stats.json")
        reload()
    }

    func reload() {
        saveQueue.sync {}
        entries = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    func flush() { saveQueue.sync {} }

    /// Play counts from a backup: the higher count and the later date win, so the same backup twice changes nothing.
    /// Returns how many songs changed.
    @discardableResult
    func merge(_ incoming: [String: Entry]) -> Int {
        var changed = 0
        for (path, entry) in incoming {
            let old = entries[path]
            let new = Entry(count: max(old?.count ?? 0, entry.count), last: max(old?.last ?? .distantPast, entry.last))
            if new != old {
                entries[path] = new
                changed += 1
            }
        }
        if changed > 0 { save() }
        return changed
    }

    /// Clear History hides plays before this moment from Recently Played. Most Played counts stay.
    private(set) var historyStart: Date = UserDefaults.standard.object(forKey: "historyStart") as? Date ?? .distantPast

    func clearHistory() {
        historyStart = Date()
        UserDefaults.standard.set(historyStart, forKey: "historyStart")
    }

    func count(for path: String) -> Int {
        entries[path]?.count ?? 0
    }

    func recordPlay(of path: String) {
        var entry = entries[path] ?? Entry(count: 0, last: Date())
        entry.count += 1
        entry.last = Date()
        entries[path] = entry
        save()
    }

    private func save() {
        let all = entries
        let url = fileURL
        saveQueue.async {
            if let data = try? JSONEncoder().encode(all) {
                SafeAtomicWriter.write(data, to: url, label: "play statistics", allowEmpty: true)
            }
        }
    }
}

/// How long each song really played: on which device, on which day. Only time the sound was heard counts (not
/// paused, seeking or waiting for data). Saved in Application Support/listening-time.json, its own file, so an older
/// build still reads play-stats.json as it was.
@Observable
final class ListeningTime {
    static let shared = ListeningTime()

    struct Bucket: Codable, Hashable {
        var seconds: Double
        var plays: Int
    }

    /// Device ID > local day ("2026-12-24") > song path > time.
    typealias Days = [String: [String: [String: Bucket]]]

    private(set) var days: Days = [:]
    /// This device's own key in `days`, the same for as long as the app is installed.
    let deviceID: String
    /// Written at most this often while playing; a pause, a new song or the app going away writes at once.
    static let saveSeconds: Double = 30

    @ObservationIgnored private let saveQueue = DispatchQueue(label: "listeningtime.save", qos: .utility)
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var lastSave: CFAbsoluteTime = 0

    init(directory: URL = AppFolder.support, deviceID: String = ListeningTime.thisDeviceID) {
        fileURL = directory.appendingPathComponent("listening-time.json")
        self.deviceID = deviceID
        reload()
        lastSave = CFAbsoluteTimeGetCurrent()
    }

    static var thisDeviceID: String {
        let key = "listeningDeviceID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    /// "2026-12-24" in the device's own time zone.
    static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    func reload() {
        saveQueue.sync {}
        days = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(Days.self, from: $0) } ?? [:]
        dirty = false
    }

    func flush() { saveQueue.sync {} }

    /// Heard time of one song on this device. Saved at most every 30 s; `saveNow()` writes what is waiting.
    func add(seconds: Double, plays: Int = 0, song path: String, at date: Date = Date()) {
        guard seconds.isFinite, seconds >= 0, plays >= 0, seconds > 0 || plays > 0,
              !path.isEmpty, !path.hasPrefix(Track.directStreamPrefix) else { return }
        let day = Self.dayKey(date)
        var bucket = days[deviceID]?[day]?[path] ?? Bucket(seconds: 0, plays: 0)
        bucket.seconds += seconds
        bucket.plays += plays
        days[deviceID, default: [:]][day, default: [:]][path] = bucket
        dirty = true
        if CFAbsoluteTimeGetCurrent() - lastSave >= Self.saveSeconds { saveNow() }
    }

    /// Time from a backup: the larger value of each bucket stays, so the same backup twice changes nothing.
    /// Returns how many buckets changed.
    @discardableResult
    func merge(_ incoming: Days) -> Int {
        var changed = 0
        for (device, byDay) in incoming {
            for (day, songs) in byDay {
                for (path, bucket) in songs {
                    let old = days[device]?[day]?[path]
                    let new = Bucket(seconds: max(old?.seconds ?? 0, bucket.seconds), plays: max(old?.plays ?? 0, bucket.plays))
                    if new != old {
                        days[device, default: [:]][day, default: [:]][path] = new
                        changed += 1
                    }
                }
            }
        }
        if changed > 0 {
            dirty = true
            saveNow()
        }
        return changed
    }

    /// Clear History: all listening time goes, on this device.
    func clear() {
        days = [:]
        dirty = true
        saveNow()
    }

    func saveNow() {
        guard dirty else { return }
        dirty = false
        lastSave = CFAbsoluteTimeGetCurrent()
        let all = days
        let url = fileURL
        saveQueue.async {
            if let data = try? JSONEncoder().encode(all) {
                SafeAtomicWriter.write(data, to: url, label: "listening time", allowEmpty: true)
            }
        }
    }

    /// Every song path named, on any device and day.
    var songPaths: Set<String> {
        Set(days.values.flatMap { $0.values.flatMap(\.keys) })
    }
}

/// Counts the time of one song that was really heard, from the player's position read four times a second.
/// A step backwards or of more than 1.5 s is a seek, not listening; no step while paused or waiting for data.
struct ListeningMeter {
    private(set) var entryID: UUID?
    private var last: Double = 0
    private var heard: Double = 0
    private var counted = false

    /// Seconds to add for this reading, and whether the song now counts as a play (half its length or 4 minutes,
    /// as for Most Played). `changedSong`: a new entry started, so the time of the last one is complete.
    mutating func read(entry: UUID, at seconds: Double, duration: Double, playing: Bool)
        -> (seconds: Double, play: Bool, changedSong: Bool) {
        guard entry == entryID else {
            let changed = entryID != nil
            entryID = entry
            last = seconds
            heard = 0
            counted = false
            return (0, false, changed)
        }
        let step = seconds - last
        last = seconds
        guard playing, step > 0, step < 1.5 else { return (0, false, false) }
        heard += step
        let needed = duration > 0 ? min(240, duration / 2) : 240
        let play = !counted && heard >= needed
        if play { counted = true }
        return (step, play, false)
    }
}

/// Lists that fill themselves.
enum SmartList: String, CaseIterable, Identifiable {
    case favourites, recentlyPlayed, recentlyAdded, mostPlayed, hiRes, dsd

    var id: String { rawValue }

    static let limit = 100

    var title: String {
        switch self {
        case .favourites: return "Favourites"
        case .recentlyPlayed: return "Recently Played"
        case .recentlyAdded: return "Recently Added"
        case .mostPlayed: return "Most Played"
        case .hiRes: return "Hi-Res"
        case .dsd: return "DSD"
        }
    }

    var icon: String {
        switch self {
        case .favourites: return "heart.fill"
        case .recentlyPlayed: return "clock.arrow.circlepath"
        case .recentlyAdded: return "clock"
        case .mostPlayed: return "chart.bar"
        case .hiRes: return "waveform"
        case .dsd: return "waveform.path"
        }
    }

    var footer: String {
        switch self {
        case .favourites:
            return "Songs you hearted, newest first. Tap the heart in Now Playing, swipe right on a song, or use Add to Favourites in any song menu."
        case .recentlyPlayed:
            return "The last \(SmartList.limit) songs you played, newest first. A song counts once it has played for half its length or 4 minutes."
        case .recentlyAdded:
            return "The \(SmartList.limit) newest songs, by file date."
        case .mostPlayed:
            return "The \(SmartList.limit) songs you play most. A play counts once a song has played for half its length or 4 minutes."
        case .hiRes:
            return "Lossless songs above CD quality (more than 16-bit or 48 kHz). DSD has its own list."
        case .dsd:
            return "DSF and DFF files."
        }
    }

    func tracks(in library: LibraryStore, stats: PlayStats) -> [Track] {
        switch self {
        case .favourites:
            return FavouritesStore.shared.paths.compactMap { library.findTrack(matching: $0) }
        case .recentlyPlayed:
            let recent = stats.entries.filter { $0.value.last > stats.historyStart }
                .sorted { $0.value.last > $1.value.last }
            return recent.lazy.compactMap { library.track(atRelativePath: $0.key) }.prefix(SmartList.limit).map { $0 }
        case .recentlyAdded:
            return Array(library.tracks.sorted { $0.modified > $1.modified }.prefix(SmartList.limit))
        case .mostPlayed:
            let played = library.tracks.compactMap { track -> (track: Track, entry: PlayStats.Entry)? in
                guard let entry = stats.entries[track.relativePath] else { return nil }
                return (track, entry)
            }
            let ranked = played.sorted { a, b in
                a.entry.count != b.entry.count ? a.entry.count > b.entry.count : a.entry.last > b.entry.last
            }
            return ranked.prefix(SmartList.limit).map { $0.track }
        case .hiRes:
            return library.tracks.filter { $0.isHiRes && !$0.isDSD }
        case .dsd:
            return library.tracks.filter { $0.isDSD }
        }
    }
}

/// M3U / M3U8 playlist files, to move playlists to and from other players and your Mac.
enum M3U {
    struct ImportResult {
        var name: String
        var paths: [String] = []
        /// Songs found in the library.
        var found = 0
        /// Kept in the playlist, greyed out until the file is on the iPhone.
        var missing = 0
        /// Web addresses, which can't be played offline.
        var skipped = 0
    }

    /// .m3u and .m3u8, whatever type the Files app gives them.
    static var contentTypes: [UTType] {
        var types: [UTType] = []
        for ext in ["m3u8", "m3u"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) { types.append(type) }
        }
        return types.isEmpty ? [.plainText] : types
    }

    /// Writes the playlist as a UTF-8 M3U8 file with paths relative to the app's music folder. Put it at the
    /// top of the same music folder on a computer and other players find the songs. A CUE track is written
    /// as "sheet.cue#03", which only this app understands. Songs in a linked folder are written relative to
    /// that folder, so the file goes at the top of it.
    static func exportFile(_ playlist: Playlist, library: LibraryStore) throws -> URL {
        var lines = ["#EXTM3U", "#PLAYLIST:\(playlist.name)"]
        for path in playlist.entries {
            if let track = library.findTrack(matching: path) {
                lines.append("#EXTINF:\(Int(track.duration.rounded())),\(track.displayArtist) - \(track.displayTitle)")
                lines.append(portablePath(track.relativePath))
            } else {
                lines.append(portablePath(path))
            }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Playlist Export", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(fileSafeName(playlist.name) + ".m3u8")
        try? FileManager.default.removeItem(at: url)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// "ext:<UUID>/Artist/01.flac" (a song in a linked folder) → "Artist/01.flac". Other paths stay as they are.
    static func portablePath(_ path: String) -> String {
        guard path.hasPrefix("ext:"), let slash = path.firstIndex(of: "/"),
              UUID(uuidString: String(path[path.index(path.startIndex, offsetBy: 4)..<slash])) != nil else { return path }
        return String(path[path.index(after: slash)...])
    }

    /// Reads a playlist file picked in the Files app. Nil if it can't be read.
    static func importFile(_ url: URL, library: LibraryStore) -> ImportResult? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), data.count < 10_000_000,
              let text = TextFileDecoder.decode(data) else { return nil }
        return parse(text, defaultName: url.deletingPathExtension().lastPathComponent, library: library)
    }

    static func parse(_ text: String, defaultName: String, library: LibraryStore) -> ImportResult {
        var result = ImportResult(name: defaultName)
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#") {
                if line.uppercased().hasPrefix("#PLAYLIST:") {
                    let name = String(line.dropFirst("#PLAYLIST:".count)).trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty { result.name = name }
                }
                continue
            }
            guard let path = normalizedPath(line) else {
                result.skipped += 1
                continue
            }
            if let track = library.findTrack(matching: path) {
                result.paths.append(track.relativePath)
                result.found += 1
            } else {
                result.paths.append(path)
                result.missing += 1
            }
        }
        return result
    }

    /// A playlist line as a path: file URLs decoded, Windows separators turned around, "./" and "../" dropped.
    /// Web addresses return nil.
    static func normalizedPath(_ line: String) -> String? {
        var path = line
        let lower = path.lowercased()
        if lower.hasPrefix("file:") {
            if let url = URL(string: path), url.isFileURL {
                path = url.path
            } else {
                path = String(path.dropFirst("file:".count))
                path = path.removingPercentEncoding ?? path
            }
        } else if lower.contains("://") {
            return nil
        }
        let parts = path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .filter { $0 != "." && $0 != ".." }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "/")
    }

    static func fileSafeName(_ name: String) -> String {
        let unsafe = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = name.components(separatedBy: unsafe).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Playlist" : cleaned
    }
}

/// Only mutated on the main thread; saving hands a copy to a background queue.
extension PlaylistStore: @unchecked Sendable {}
extension PlayStats: @unchecked Sendable {}
extension ListeningTime: @unchecked Sendable {}
