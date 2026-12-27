import CryptoKit
import Foundation
import ImageIO
import UIKit

/// Saves cover art once per unique image and serves downsampled thumbnails.
///
/// Keys: "emb:<sha256>" for art embedded in tags (stored in Caches/Artwork),
///       "file:<relative path>" for a cover image next to the music (cover.jpg, folder.jpg...),
///       "own:<sha256>" for a cover the user added in the app (Application Support/Covers, see `CoverStore`).
final class ArtworkStore {
    static let shared = ArtworkStore()

    private let cache = NSCache<NSString, UIImage>()
    private let directory: URL

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = caches.appendingPathComponent("Artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cache.countLimit = 400
        // Also capped by memory: a few big Now Playing covers count as much as many small thumbnails.
        cache.totalCostLimit = 80 * 1024 * 1024
    }

    /// Stores embedded image data and returns its key.
    func store(embedded data: Data) -> String {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let url = directory.appendingPathComponent(hash)
        if !FileManager.default.fileExists(atPath: url.path) {
            SafeAtomicWriter.write(data, to: url, label: "embedded artwork")
        }
        return "emb:" + hash
    }

    func fileURL(for key: String) -> URL? {
        if key.hasPrefix("emb:") {
            return directory.appendingPathComponent(String(key.dropFirst(4)))
        }
        if key.hasPrefix("file:") {
            let rel = String(key.dropFirst(5))
            if let extURL = ExternalFolderStore.shared.resolveExtPath(rel) {
                return extURL
            }
            return LibraryStore.musicRoot.appendingPathComponent(rel)
        }
        if key.hasPrefix(CoverStore.keyPrefix) {
            return CoverStore.shared.fileURL(hash: String(key.dropFirst(CoverStore.keyPrefix.count)))
        }
        return nil
    }

    /// The thumbnail if it is in memory already; never reads a file. Safe to call from any thread.
    func cachedImage(for key: String, maxPixels: Int) -> UIImage? {
        cache.object(forKey: "\(key)#\(maxPixels)" as NSString)
    }

    /// Thumbnail no larger than `maxPixels` on its long side. Safe to call from any thread.
    func image(for key: String, maxPixels: Int) -> UIImage? {
        let cacheKey = "\(key)#\(maxPixels)" as NSString
        if let img = cache.object(forKey: cacheKey) { return img }
        guard let url = fileURL(for: key),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        let img = UIImage(cgImage: cg)
        cache.setObject(img, forKey: cacheKey, cost: cg.bytesPerRow * cg.height)
        return img
    }

    /// Names of cover images looked for next to the music when a file has no embedded art.
    static let folderImageNames = ["cover", "folder", "front", "albumart", "album", "artwork"]
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "webp"]
}

// MARK: - Covers added by the user

/// Covers the user picked in the app (search, Photos, a file). Kept in Application Support/Covers as
/// "<sha256>.jpg", with covers.json mapping an owner (an album, or one song without an album name) to its picture.
/// The music files are never changed. The library shows these over the file's own art (`LibraryStore`).
final class CoverStore {
    static let shared = CoverStore(directory: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Covers", isDirectory: true))

    /// Artwork keys of own covers: "own:<sha256>".
    static let keyPrefix = "own:"
    /// Longest side of a saved cover, in pixels.
    static let maxPixels = 1200
    /// Pictures (downloaded or chosen) bigger than this are refused.
    static let maxBytes = 15 * 1024 * 1024

    let directory: URL
    private var map: [String: String] = [:]
    private let lock = NSLock()

    init(directory: URL) {
        self.directory = directory
        if let data = try? Data(contentsOf: mapURL),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            map = saved
        }
    }

    /// Reads covers.json again (after Undo Last Restore).
    func reload() {
        let saved = (try? Data(contentsOf: mapURL)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        lock.withLock { map = saved }
    }

    /// Owner -> picture hash, for a backup.
    func savedMap() -> [String: String] { lock.withLock { map } }

    /// Covers from a backup, whose pictures are in the folder already. An owner that has a cover here gets the
    /// backup's only when `replaces` says so. Returns how many owners changed.
    @discardableResult
    func merge(_ incoming: [String: String], replaces: (_ old: String, _ new: String) -> Bool) -> Int {
        var changed = 0
        var dropped: [String] = []
        for (owner, hash) in incoming where FileManager.default.fileExists(atPath: fileURL(hash: hash).path) {
            lock.withLock {
                let old = map[owner]
                guard old != hash else { return }
                if let old {
                    let hasFile = FileManager.default.fileExists(atPath: fileURL(hash: old).path)
                    guard !hasFile || replaces(old, hash) else { return }
                    dropped.append(old)
                }
                map[owner] = hash
                changed += 1
            }
        }
        dropped.forEach(deleteIfUnused)
        if changed > 0 { saveMap() }
        return changed
    }

    private var mapURL: URL { directory.appendingPathComponent("covers.json") }

    func fileURL(hash: String) -> URL { directory.appendingPathComponent(hash + ".jpg") }

    /// Who a cover belongs to: the whole album when the song has an album name, otherwise this one song.
    /// The album part matches how `LibraryStore` groups albums.
    static func ownerKey(for track: Track) -> String {
        if let album = track.album, !album.trimmingCharacters(in: .whitespaces).isEmpty {
            return "album:" + track.displayAlbumArtist.lowercased() + "\u{1F}" + track.displayAlbum.lowercased()
        }
        return "song:" + track.relativePath
    }

    /// Songs that can get a cover: not a song streamed from another device, not a mirrored one.
    static func canHaveCover(_ track: Track) -> Bool {
        !track.relativePath.hasPrefix("mirror:")
            && !track.relativePath.hasPrefix(Track.directStreamPrefix)
            && !track.filePath.hasPrefix(Track.directStreamPrefix)
    }

    /// Artwork key of the user's own cover for this song, or nil (also when its file has gone missing).
    func artworkKey(for track: Track) -> String? {
        guard let hash = lock.withLock({ map[CoverStore.ownerKey(for: track)] }),
              FileManager.default.fileExists(atPath: fileURL(hash: hash).path) else { return nil }
        return CoverStore.keyPrefix + hash
    }

    func hasOwnCover(for track: Track) -> Bool { artworkKey(for: track) != nil }

    /// Owner key -> "own:<hash>" for every cover whose file is there. One call per library update.
    func allArtworkKeys() -> [String: String] {
        let current = lock.withLock { map }
        var present: [String: Bool] = [:]
        var result: [String: String] = [:]
        for (owner, hash) in current {
            let exists = present[hash] ?? FileManager.default.fileExists(atPath: fileURL(hash: hash).path)
            present[hash] = exists
            if exists { result[owner] = CoverStore.keyPrefix + hash }
        }
        return result
    }

    /// Saves a picture already made by `normalizedJPEG` as the cover for this song's owner. Returns its artwork key.
    @discardableResult
    func store(jpeg: Data, for track: Track) -> String? {
        let hash = SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined()
        let url = fileURL(hash: hash)
        if !FileManager.default.fileExists(atPath: url.path) {
            guard SafeAtomicWriter.write(jpeg, to: url, label: "cover picture") else { return nil }
        }
        return use(hash: hash, for: track)
    }

    /// Gives this song's owner a picture that is already saved (from "Your Covers"): the same file, no copy.
    /// nil when that picture's file is gone.
    @discardableResult
    func use(hash: String, for track: Track) -> String? {
        let url = fileURL(hash: hash)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let owner = CoverStore.ownerKey(for: track)
        let old: String? = lock.withLock {
            let old = map[owner]
            map[owner] = hash
            return old
        }
        if let old, old != hash { deleteIfUnused(old) }
        // The file's date says when it was last used, for the "Your Covers" order.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        saveMap()
        return CoverStore.keyPrefix + hash
    }

    /// Pictures added on this device that are still in use, newest first, each once (hashes).
    func recentPictures(limit: Int = 20) -> [String] {
        let hashes = Set(lock.withLock { map.values })
        let dated: [(hash: String, date: Date)] = hashes.compactMap { hash in
            guard let date = (try? fileURL(hash: hash).resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate else { return nil }
            return (hash, date)
        }
        return dated
            .sorted { $0.date != $1.date ? $0.date > $1.date : $0.hash < $1.hash }
            .prefix(limit)
            .map(\.hash)
    }

    /// Takes the user's cover away from this song's owner. The picture file goes only when nothing else uses it.
    func remove(for track: Track) {
        let owner = CoverStore.ownerKey(for: track)
        guard let old = lock.withLock({ map.removeValue(forKey: owner) }) else { return }
        deleteIfUnused(old)
        saveMap()
    }

    private func deleteIfUnused(_ hash: String) {
        let used = lock.withLock { map.values.contains(hash) }
        if !used { try? FileManager.default.removeItem(at: fileURL(hash: hash)) }
    }

    private func saveMap() {
        let current = lock.withLock { map }
        guard let data = try? JSONEncoder().encode(current) else { return }
        SafeAtomicWriter.write(data, to: mapURL, label: "cover list", allowEmpty: true)
    }

    /// Any picture data → a JPEG at most `maxPixels` on its long side, on white, without metadata (no location).
    /// nil when the data isn't a picture ImageIO can read, or is too big.
    static func normalizedJPEG(from data: Data, maxPixels: Int = CoverStore.maxPixels) -> Data? {
        guard !data.isEmpty, data.count <= maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              image.width > 0, image.height > 0 else { return nil }
        // Draw on white in sRGB: a see-through PNG gets a clean background, and nothing but pixels is kept.
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(rect)
        context.draw(image, in: rect)
        guard let flat = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, flat, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }
}

extension CoverStore: @unchecked Sendable {}

// MARK: - Cover search (MusicBrainz + Cover Art Archive)

/// One album found on MusicBrainz. Its picture comes from the Cover Art Archive.
struct CoverCandidate: Identifiable, Hashable, Sendable {
    /// MusicBrainz release group id.
    let id: String
    let title: String
    let artist: String
    var year: String?
    /// For an album found through one of its songs: that song's title.
    var songTitle: String? = nil
    /// MusicBrainz's match score (0 to 100).
    var score: Int = 0
    /// "Album", "Single", "EP"… and "Compilation", "Live"… (only known for an artist's own list).
    var primaryType: String? = nil
    var secondaryTypes: [String] = []

    func imageURL(size: Int) -> URL {
        URL(string: "https://coverartarchive.org/release-group/\(id)/front-\(size)")!
    }
}

/// Finds album covers: MusicBrainz for the names (at most one request a second, as it asks),
/// the Cover Art Archive for the pictures. Only the search words are sent.
enum CoverSearch {
    enum Failure: Error, Equatable {
        /// No connection or a time-out.
        case offline
        /// MusicBrainz said it is too busy (503), or another server error.
        case busy
        /// The picture couldn't be loaded or isn't usable.
        case badImage
    }

    static let userAgent = "HiResPlayer/3.0 (personal non-commercial app)"
    /// Most tiles shown for one search.
    static let maxResults = 40

    /// Starting words: the album and its artist, or the song and its artist when there is no album name.
    static func suggestedQuery(for track: Track) -> String {
        if let album = track.album, !album.trimmingCharacters(in: .whitespaces).isEmpty {
            let artist = OnlineLyrics.cleanedArtist(track.displayAlbumArtist)
            let title = OnlineLyrics.cleaned(album)
            return [artist == "Unknown Artist" ? "" : artist, title.isEmpty ? album : title]
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        return OnlineLyrics.suggestedQuery(for: track)
    }

    /// Words that name nothing: a ripper's or player's stand-in such as "Track 02", "02 Track 02", "Audio 1",
    /// "Unknown" or only digits. Searching them finds random covers, so the sheet asks for a name instead.
    static func isGenericName(_ text: String) -> Bool {
        let fillers: Set<String> = ["track", "tracks", "audio", "unknown", "artist", "album", "untitled", "title",
                                    "song", "disc", "disk", "cd", "side", "no", "number", "various", "artists",
                                    "unknown artist", "new", "recording", "voice", "memo"]
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        // Digits only, or digits mixed with stand-in words; real words of any language (Burmese too) stay.
        return words.allSatisfy { word in word.allSatisfy(\.isNumber) || fillers.contains(word) }
    }

    /// `kind` is "release-group" or "recording". "+" is encoded too (URLComponents leaves it, and it would read as a space).
    /// `dismax` reads the words as plain words; without it they are a field query such as artist:"…".
    static func searchURL(kind: String, query: String, dismax: Bool = true) -> URL? {
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/\(kind)/")!
        components.queryItems = [URLQueryItem(name: "query", value: query)]
            + (dismax ? [URLQueryItem(name: "dismax", value: "true")] : [])
            + [URLQueryItem(name: "fmt", value: "json"), URLQueryItem(name: "limit", value: "25")]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    // MARK: Parsing

    private struct Credit: Decodable {
        let name: String?
        let joinphrase: String?
    }

    private static func artistName(_ credits: [Credit]?) -> String {
        (credits ?? []).map { ($0.name ?? "") + ($0.joinphrase ?? "") }.joined()
            .trimmingCharacters(in: .whitespaces)
    }

    private static func year(_ date: String?) -> String? {
        guard let date, date.count >= 4 else { return nil }
        let y = String(date.prefix(4))
        return y.allSatisfy(\.isNumber) ? y : nil
    }

    private struct ReleaseGroupList: Decodable {
        struct Group: Decodable {
            let id: String
            let title: String?
            let score: Int?
            let firstReleaseDate: String?
            let artistCredit: [Credit]?
            let primaryType: String?
            let secondaryTypes: [String]?
            enum CodingKeys: String, CodingKey {
                case id, title, score
                case firstReleaseDate = "first-release-date"
                case artistCredit = "artist-credit"
                case primaryType = "primary-type"
                case secondaryTypes = "secondary-types"
            }
        }
        let groups: [Group]?
        enum CodingKeys: String, CodingKey { case groups = "release-groups" }
    }

    private struct RecordingList: Decodable {
        struct Recording: Decodable {
            let title: String?
            let score: Int?
            let artistCredit: [Credit]?
            let releases: [Release]?
            enum CodingKeys: String, CodingKey {
                case title, score, releases
                case artistCredit = "artist-credit"
            }
        }
        struct Release: Decodable {
            struct Group: Decodable {
                let id: String
                let title: String?
            }
            let date: String?
            let artistCredit: [Credit]?
            let releaseGroup: Group?
            enum CodingKeys: String, CodingKey {
                case date
                case artistCredit = "artist-credit"
                case releaseGroup = "release-group"
            }
        }
        let recordings: [Recording]?
    }

    static func parseReleaseGroups(_ data: Data) -> [CoverCandidate] {
        guard let list = try? JSONDecoder().decode(ReleaseGroupList.self, from: data) else { return [] }
        return (list.groups ?? []).map {
            CoverCandidate(id: $0.id, title: $0.title ?? "", artist: artistName($0.artistCredit), year: year($0.firstReleaseDate),
                           score: $0.score ?? 0, primaryType: $0.primaryType, secondaryTypes: $0.secondaryTypes ?? [])
        }
    }

    /// The albums the found songs are on, in the order found.
    static func parseRecordings(_ data: Data) -> [CoverCandidate] {
        guard let list = try? JSONDecoder().decode(RecordingList.self, from: data) else { return [] }
        var result: [CoverCandidate] = []
        for recording in list.recordings ?? [] {
            for release in recording.releases ?? [] {
                guard let group = release.releaseGroup else { continue }
                let artist = artistName(release.artistCredit)
                result.append(CoverCandidate(id: group.id, title: group.title ?? "",
                                             artist: artist.isEmpty ? artistName(recording.artistCredit) : artist,
                                             year: year(release.date), songTitle: recording.title,
                                             score: recording.score ?? 0))
            }
        }
        return result
    }

    /// For comparing titles: lower case, no accents, letters and digits only ("Yesterday, Once More" = "yesterday once more").
    /// Only accents on Latin letters go: Burmese, Thai, Hindi and Japanese signs are kept (ဝိုင်း is not ဝင်း, ガ is not カ),
    /// as `testNameFoldingKeepsBurmeseSigns` checks.
    static func comparable(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// True when the artist's name is in the words as whole words ("ဝေလ နောင်တ" has "ဝေလ"). Both `comparable`.
    static func words(_ words: String, contain name: String) -> Bool {
        !name.isEmpty && (" " + words + " ").contains(" " + name + " ")
    }

    /// Search order: albums titled exactly as the words (or as the words without the artist's name; that artist's
    /// first, then artists whose songs were found most often), then the albums of songs titled so by that artist,
    /// then that artist's other albums, then the albums of other songs titled so, then everything else.
    /// Ties keep one fixed order: higher score, then the place MusicBrainz gave, then the id.
    /// `artistAlbums` is a singer's own list, placed before the plain album list. Each album once, at most `limit`.
    static func ranked(albums: [CoverCandidate], songs: [CoverCandidate], query: String,
                       artist: String? = nil, artistAlbums: [CoverCandidate] = [],
                       limit: Int = maxResults) -> [CoverCandidate] {
        let wanted = comparable(query)
        let artistKey = artist.map(comparable) ?? ""
        var titles: Set<String> = [wanted]
        if words(wanted, contain: artistKey) {
            let rest = (" " + wanted + " ").replacingOccurrences(of: " " + artistKey + " ", with: " ")
                .trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { titles.insert(rest) }
        }
        titles.remove("")
        func byArtist(_ c: CoverCandidate) -> Bool { !artistKey.isEmpty && comparable(c.artist) == artistKey }
        var votes: [String: Int] = [:]
        for song in songs { votes[comparable(song.artist), default: 0] += 1 }

        typealias Placed = (offset: Int, element: CoverCandidate)
        func steady(_ a: Placed, _ b: Placed) -> Bool {
            if a.element.score != b.element.score { return a.element.score > b.element.score }
            if a.offset != b.offset { return a.offset < b.offset }
            return a.element.id < b.element.id
        }
        func ordered(_ list: [CoverCandidate], where keep: (CoverCandidate) -> Bool = { _ in true },
                     by first: ((CoverCandidate, CoverCandidate) -> Bool?)? = nil) -> [CoverCandidate] {
            list.enumerated().filter { keep($0.element) }
                .sorted { a, b in first?(a.element, b.element) ?? steady(a, b) }
                .map(\.element)
        }

        let exactAlbums = ordered(artistAlbums + albums, where: { titles.contains(comparable($0.title)) }) { a, b in
            let va = votes[comparable(a.artist)] ?? 0
            let vb = votes[comparable(b.artist)] ?? 0
            return va != vb ? va > vb : nil
        }
        // With a known artist, other artists' albums of that name wait until the artist's own have been shown.
        let exactByArtist = artistKey.isEmpty ? exactAlbums : exactAlbums.filter(byArtist)
        let isExactSong: (CoverCandidate) -> Bool = { $0.songTitle.map { titles.contains(comparable($0)) } ?? false }
        let exactSongsByArtist = ordered(songs, where: { isExactSong($0) && byArtist($0) })
        let artistOwn = ordered(artistAlbums + albums + songs, where: byArtist)
        let exactSongs = ordered(songs, where: isExactSong)
        return merge([exactByArtist, exactSongsByArtist, artistOwn, exactAlbums, exactSongs,
                      ordered(albums), ordered(songs)], limit: limit)
    }

    /// Joins lists in order, each album once (the earliest year seen is kept), at most `limit`.
    static func merge(_ lists: [[CoverCandidate]], limit: Int = maxResults) -> [CoverCandidate] {
        var result: [CoverCandidate] = []
        var index: [String: Int] = [:]
        for candidate in lists.joined() {
            if let i = index[candidate.id] {
                if let y = candidate.year, result[i].year.map({ y < $0 }) ?? true { result[i].year = y }
                continue
            }
            guard result.count < limit else { continue }
            index[candidate.id] = result.count
            result.append(candidate)
        }
        return result
    }

    // MARK: Network

    /// Follows the Cover Art Archive's redirects over https only (an http hop is moved to https,
    /// so App Transport Security never has to be loosened).
    private final class HTTPSRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            var upgraded = request
            if let url = request.url, url.scheme?.lowercased() == "http",
               var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                components.scheme = "https"
                upgraded.url = components.url
            }
            completionHandler(upgraded)
        }
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
        config.timeoutIntervalForRequest = 15
        config.urlCache = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 40 * 1024 * 1024)
        return URLSession(configuration: config, delegate: HTTPSRedirects(), delegateQueue: nil)
    }()

    /// MusicBrainz allows one request a second. Each caller takes the next free moment before it waits,
    /// so two requests that arrive together never go out together. A caller cancelled while waiting gives its
    /// moment back, so a new search right after a cancelled one doesn't wait for a request that never went out.
    actor Pacer {
        private var next = Date.distantPast
        /// The last moment taken and the free moment before it, so it can be given back.
        private var lastTaken: (slot: Date, before: Date)?
        let interval: TimeInterval
        init(interval: TimeInterval = 1.1) { self.interval = interval }

        /// Takes the next free moment.
        func take(now: Date = Date()) -> Date {
            let slot = max(now, next)
            lastTaken = (slot, next)
            next = slot.addingTimeInterval(interval)
            return slot
        }

        /// Takes the next free moment and says how long to wait for it.
        func reserve(now: Date = Date()) -> TimeInterval {
            take(now: now).timeIntervalSince(now)
        }

        /// A moment that was not used: free again, unless a later caller has taken the one after it.
        func giveBack(_ slot: Date) {
            guard let lastTaken, lastTaken.slot == slot else { return }
            next = lastTaken.before
            self.lastTaken = nil
        }

        func wait() async throws {
            let slot = take()
            do {
                let gap = slot.timeIntervalSinceNow
                if gap > 0 { try await Task.sleep(nanoseconds: UInt64(gap * 1_000_000_000)) }
                try Task.checkCancellation()
            } catch {
                giveBack(slot)
                throw error
            }
        }
    }

    private static let pacer = Pacer()

    /// Tries for one MusicBrainz request when it is busy, and the longest time spent waiting between them.
    /// MusicBrainz often answers 503 with "Retry-After: 1" and then works a second later, so the first pauses
    /// are short; they grow only when it stays busy.
    static let maxTries = 9
    static let maxBusyWait: TimeInterval = 20
    static let retryPauses: [TimeInterval] = [1.1, 1.1, 1.5, 2, 2, 3, 3, 3]

    /// Answers worth asking again after a pause: busy, too many requests, or a gateway error.
    static func isBusy(status: Int) -> Bool { [429, 500, 502, 503, 504].contains(status) }

    /// Pause before try `attempt + 2`: never shorter than the server's Retry-After (however long) or the
    /// one-request-a-second pacing. "Too many requests" (429) without a Retry-After waits at least 3 s.
    static func retryDelay(attempt: Int, retryAfter: TimeInterval?, status: Int = 503) -> TimeInterval {
        let base = retryPauses[min(max(attempt, 0), retryPauses.count - 1)]
        let asked = retryAfter ?? (status == 429 ? 3 : 0)
        return max(base, asked, 1.1)
    }

    /// One MusicBrainz answer. When it is busy: up to `maxTries` tries with short, then growing pauses (20 s at most);
    /// `onBusy` is told before each pause. Cancelling stops at once.
    private static func musicBrainz(_ url: URL, onBusy: (@Sendable () -> Void)?) async throws -> Data {
        var waited: TimeInterval = 0
        var attempt = 0
        let started = Date()
        while true {
            try await pacer.wait()
            var status = 0
            var retryAfter: TimeInterval?
            var data = Data()
            do {
                let response: URLResponse
                (data, response) = try await session.data(from: url)
                let http = response as? HTTPURLResponse
                status = http?.statusCode ?? 0
                retryAfter = http?.value(forHTTPHeaderField: "Retry-After").flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                // A time-out or a dropped connection may work next time; no connection at all won't.
                let code = (error as? URLError)?.code
                guard code == .timedOut || code == .networkConnectionLost else { throw Failure.offline }
                status = -1
            }
            if status == 200 { return data }
            let failure: Failure = status == -1 ? .offline : .busy
            guard status == -1 || isBusy(status: status), attempt < maxTries - 1 else { throw failure }
            let delay = retryDelay(attempt: attempt, retryAfter: retryAfter, status: status)
            // Pauses add up to about 20 s at most; slow answers (time-outs) end it after 40 s in all.
            guard waited + delay <= maxBusyWait, Date().timeIntervalSince(started) + delay <= 2 * maxBusyWait
            else { throw failure }
            onBusy?()
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            waited += delay
            attempt += 1
        }
    }

    /// The parts of one search. Each is one MusicBrainz request.
    enum Part: String, Sendable, Hashable, CaseIterable {
        /// Albums found by their name.
        case albums
        /// Albums of songs found by their name.
        case songs
        /// The singer search: artists named exactly as (some of) the words.
        case artist
        /// The found singer's own albums.
        case artistAlbums
    }

    /// A MusicBrainz artist whose name, sort name or an alias is exactly some of the search words.
    struct ArtistMatch: Sendable, Equatable {
        let id: String
        let name: String
        /// The words it matched ("Carpenters" in "Carpenters Yesterday Once More").
        let words: String
        let score: Int
        /// It matched only the first or last words, not all the words or a tag: it is used only when
        /// the album or song search shows it with the other words.
        let partial: Bool
        /// `nameKey` of its name, sort name and aliases.
        let keys: Set<String>
    }

    struct Results: Sendable, Equatable {
        /// The singer named in the words, if one has exactly that name.
        var artist: ArtistMatch? = nil
        /// "Albums by …": the singer's own albums, best first.
        var artistAlbums: [CoverCandidate] = []
        /// "Other results": the album and song search, without the albums above.
        var others: [CoverCandidate] = []
        /// Only the singer's name was searched and the singer has albums: the other results wait for
        /// "Show Other Results".
        var othersWaiting = false
        /// The singer search answered, no singer has exactly these words as a name, and no album or song
        /// has them as its title: "No singer with exactly this name."
        var noSuchSinger = false
        /// Parts MusicBrainz couldn't answer this time (busy or offline). Asking again fetches only these.
        var missing: Set<Part> = []
        /// Everything, in the order shown.
        var candidates: [CoverCandidate] { artistAlbums + others }
    }

    /// Gets one MusicBrainz answer (the URL only). Tests give their own.
    typealias Fetch = @Sendable (URL) async throws -> Data

    // MARK: Singer first

    /// Words as searched: trimmed, Zawgyi turned into Unicode, composed (NFC), so every device asks the same.
    static func cleanedWords(_ text: String) -> String {
        Myanmar.fixed(text.trimmingCharacters(in: .whitespacesAndNewlines)).precomposedStringWithCanonicalMapping
    }

    /// For comparing names: `comparable` without spaces ("Phyu Phyu  Kyaw-Thein" = "phyuphyukyawthein").
    static func nameKey(_ text: String) -> String {
        comparable(text).replacingOccurrences(of: " ", with: "")
    }

    /// Words that may be a singer's name.
    struct NameCandidate: Equatable, Sendable {
        let words: String
        /// The first or last words only (not all the words, not a tag).
        let partial: Bool
    }

    /// The song's artist tags that are in the words, all the words, then the leading and trailing groups of words
    /// (longest first, up to 4 words), so "Carpenters Yesterday Once More" and "ဝေလ နောင်တ" find the singer. Each once.
    static func artistCandidates(_ text: String, tags: [String] = []) -> [NameCandidate] {
        let w = cleanedWords(text)
        let key = comparable(w)
        var list: [NameCandidate] = []
        var seen: Set<String> = []
        func add(_ name: String, partial: Bool) {
            let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let k = nameKey(n)
            guard !k.isEmpty, seen.insert(k).inserted else { return }
            list.append(NameCandidate(words: n, partial: partial))
        }
        for tag in tags.map({ cleanedWords(OnlineLyrics.cleanedArtist($0)) }) where words(key, contain: comparable(tag)) {
            add(tag, partial: false)
        }
        add(w, partial: false)
        let parts = w.split(whereSeparator: \.isWhitespace).map(String.init)
        if parts.count > 1 {
            for k in stride(from: min(parts.count - 1, 4), through: 1, by: -1) {
                add(parts.prefix(k).joined(separator: " "), partial: true)
                add(parts.suffix(k).joined(separator: " "), partial: true)
            }
        }
        return list
    }

    /// One artist search for all the candidates: "a" OR "b" OR …, each quoted with Lucene's characters escaped.
    static func artistSearchURL(_ candidates: [NameCandidate]) -> URL? {
        guard !candidates.isEmpty else { return nil }
        let query = candidates.map { "\"\(luceneEscaped($0.words))\"" }.joined(separator: " OR ")
        return searchURL(kind: "artist", query: query, dismax: false)
    }

    /// The singer's own albums (MusicBrainz's browse list, up to 100).
    static func artistAlbumsURL(id: String) -> URL? {
        guard !id.isEmpty, id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/release-group")!
        components.queryItems = [URLQueryItem(name: "artist", value: id), URLQueryItem(name: "limit", value: "100"),
                                 URLQueryItem(name: "fmt", value: "json")]
        return components.url
    }

    struct FoundArtist: Decodable, Sendable, Equatable {
        struct Alias: Decodable, Sendable, Equatable {
            let name: String?
            let sortName: String?
            enum CodingKeys: String, CodingKey {
                case name
                case sortName = "sort-name"
            }
        }
        let id: String
        let name: String?
        let sortName: String?
        let score: Int?
        let aliases: [Alias]?
        enum CodingKeys: String, CodingKey {
            case id, name, score, aliases
            case sortName = "sort-name"
        }

        var allNames: [String] {
            ([name, sortName] + (aliases ?? []).flatMap { [$0.name, $0.sortName] }).compactMap { $0 }
        }
    }

    private struct ArtistList: Decodable { let artists: [FoundArtist]? }

    static func parseArtists(_ data: Data) -> [FoundArtist] {
        (try? JSONDecoder().decode(ArtistList.self, from: data))?.artists ?? []
    }

    /// Artists whose name, sort name or an alias equals a candidate, case, accents, spaces and punctuation aside
    /// (Burmese signs count). Best first: all the words or a tag before part of the words, then the longest
    /// candidate, then the higher score, then MusicBrainz's order.
    static func matchingArtists(_ found: [FoundArtist], candidates: [NameCandidate]) -> [ArtistMatch] {
        var matches: [(offset: Int, match: ArtistMatch)] = []
        for (offset, artist) in found.enumerated() {
            let keys = Set(artist.allNames.map(nameKey).filter { !$0.isEmpty })
            let fitting = candidates.filter { keys.contains(nameKey($0.words)) }
            guard let best = fitting.min(by: { a, b in
                a.partial != b.partial ? !a.partial : nameKey(a.words).count > nameKey(b.words).count
            }) else { continue }
            matches.append((offset, ArtistMatch(id: artist.id, name: artist.name ?? best.words, words: best.words,
                                                score: artist.score ?? 0, partial: best.partial, keys: keys)))
        }
        return matches.sorted { a, b in
            let x = a.match, y = b.match
            if x.partial != y.partial { return !x.partial }
            let lx = nameKey(x.words).count, ly = nameKey(y.words).count
            if lx != ly { return lx > ly }
            if x.score != y.score { return x.score > y.score }
            return a.offset < b.offset
        }.map(\.match)
    }

    /// The words without the singer's name, `comparable` ("Carpenters Yesterday Once More" → "yesterday once more").
    static func rest(of text: String, without name: String) -> String {
        let key = comparable(text)
        let n = comparable(name)
        if nameKey(key) == nameKey(n) { return "" }
        guard !n.isEmpty, let range = (" " + key + " ").range(of: " " + n + " ") else { return key }
        var padded = " " + key + " "
        padded.replaceSubrange(range, with: " ")
        return padded.trimmingCharacters(in: .whitespaces)
    }

    /// 0 albums, 1 EPs, 2 singles, 3 compilations, live albums and the rest.
    static func kindRank(_ c: CoverCandidate) -> Int {
        guard c.secondaryTypes.isEmpty else { return 3 }
        switch c.primaryType?.lowercased() {
        case "album": return 0
        case "ep": return 1
        case "single": return 2
        default: return 3
        }
    }

    /// A singer's own list: albums, then EPs, singles, then compilations and the rest; newest first inside each
    /// (no year last), then title, then id, so the order is the same every time.
    static func artistOrder(_ albums: [CoverCandidate]) -> [CoverCandidate] {
        albums.sorted { a, b in
            let ka = kindRank(a), kb = kindRank(b)
            if ka != kb { return ka < kb }
            if a.year != b.year {
                guard let ya = a.year else { return false }
                guard let yb = b.year else { return true }
                return ya > yb
            }
            if a.title != b.title { return a.title < b.title }
            return a.id < b.id
        }
    }

    /// "Albums by …": the singer's albums titled as the other words first (from its own list, then from the album
    /// search, as the own list stops at 100), then the albums holding a song of that title by this singer (from the
    /// song search), then the singer's other albums in `artistOrder`.
    static func artistSection(_ own: [CoverCandidate], albums: [CoverCandidate] = [], songs: [CoverCandidate],
                              artist: ArtistMatch, rest: String) -> [CoverCandidate] {
        let ordered = artistOrder(own)
        guard !rest.isEmpty else { return ordered }
        let byArtist: (CoverCandidate) -> Bool = { artist.keys.contains(nameKey($0.artist)) }
        let exact = ordered.filter { comparable($0.title) == rest }
        let exactFound = albums.filter { byArtist($0) && comparable($0.title) == rest }
        let songAlbums = songs.filter { byArtist($0) && $0.songTitle.map(comparable) == rest }
        let songIDs = Set(songAlbums.map(\.id))
        return merge([exact, exactFound, ordered.filter { songIDs.contains($0.id) }, songAlbums, ordered], limit: 100)
    }

    /// How many of a singer's covers show before "Show All".
    static let artistPreviewCount = 12

    /// The singer's covers to show (without those the archive has no picture for), and how many there are in all.
    /// Folded: the first `limit`, so "Other results" stays near; the albums matching the other words are first anyway.
    static func artistPreview(_ albums: [CoverCandidate], hidden: Set<String>, expanded: Bool,
                              limit: Int = artistPreviewCount) -> (shown: [CoverCandidate], total: Int) {
        let showable = albums.filter { !hidden.contains($0.id) }
        return (expanded ? showable : Array(showable.prefix(max(limit, 0))), showable.count)
    }

    /// A singer found from only part of the words counts when the results show it with the other words: an album
    /// or a song of that title by it ("Carpenters" with their "Yesterday Once More", "ဝေလ" with his song "နောင်တ").
    /// So "Yesterday Once More" alone doesn't turn into "Albums by Once More".
    static func confirmed(_ partial: [ArtistMatch], text: String, albums: [CoverCandidate],
                          songs: [CoverCandidate]) -> ArtistMatch? {
        partial.first { match in
            let rest = rest(of: text, without: match.words)
            guard !rest.isEmpty else { return false }
            return albums.contains { match.keys.contains(nameKey($0.artist)) && comparable($0.title) == rest }
                || songs.contains { match.keys.contains(nameKey($0.artist)) && $0.songTitle.map(comparable) == rest }
        }
    }

    /// True when an album or a song in the list is titled exactly as the words.
    static func hasExactTitle(_ list: [CoverCandidate], text: String) -> Bool {
        let key = comparable(text)
        return !key.isEmpty && list.contains { comparable($0.title) == key || $0.songTitle.map(comparable) == key }
    }

    /// Reads MusicBrainz answers for one search: kept answers first, failures noted by part.
    private final class Loader: @unchecked Sendable {
        let cache: MusicBrainzCache
        let get: Fetch
        var missing: Set<Part> = []
        var failure: Failure?
        init(cache: MusicBrainzCache, get: @escaping Fetch) {
            self.cache = cache
            self.get = get
        }

        func load(_ url: URL?, _ part: Part) async throws -> Data? {
            guard let url else { return nil }
            if let kept = cache.data(for: url) { return kept }
            do {
                let data = try await get(url)
                if isAnswer(data) {
                    cache.store(data, for: url)
                    return data
                }
                failure = failure ?? .busy
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                failure = failure ?? (error as? Failure ?? .offline)
            }
            missing.insert(part)
            return nil
        }

        /// The singer's own albums, with the singer's name on each, in `artistOrder`.
        func albums(of artist: ArtistMatch) async throws -> [CoverCandidate] {
            let list = (try await load(artistAlbumsURL(id: artist.id), .artistAlbums)).map(parseReleaseGroups) ?? []
            return artistOrder(list.map { c in
                guard c.artist.isEmpty else { return c }
                return CoverCandidate(id: c.id, title: c.title, artist: artist.name, year: c.year, score: c.score,
                                      primaryType: c.primaryType, secondaryTypes: c.secondaryTypes)
            })
        }
    }

    /// The first half of a search: the singer named in the words and that singer's albums (two requests).
    struct ArtistStep: Sendable {
        let text: String
        var results = Results()
        /// Singers matching only part of the words, for `finish` to confirm.
        var partial: [ArtistMatch] = []
        /// The singer search was answered (so "no such singer" can be said).
        var answered = false
        var failure: Failure?
    }

    /// Looks for a singer named exactly as the words (or the song's artist tag in them, or the words' first or
    /// last words), and gets that singer's albums. When only the singer's name was searched and it has albums,
    /// `othersWaiting` is set. Never throws for a busy server: `missing` says what is left out.
    static func findArtist(_ query: String, tags: [String] = [], cache: MusicBrainzCache = .shared,
                           onBusy: (@Sendable () -> Void)? = nil, fetch: Fetch? = nil) async throws -> ArtistStep {
        let text = cleanedWords(query)
        var step = ArtistStep(text: text)
        let candidates = artistCandidates(text, tags: tags)
        guard let url = artistSearchURL(candidates) else { return step }
        let loader = Loader(cache: cache, get: fetch ?? { try await musicBrainz($0, onBusy: onBusy) })
        if let data = try await loader.load(url, .artist) {
            step.answered = true
            let matches = matchingArtists(parseArtists(data), candidates: candidates)
            step.partial = matches.filter(\.partial)
            if let best = matches.first(where: { !$0.partial }) {
                step.results.artist = best
                step.results.artistAlbums = try await loader.albums(of: best)
                step.results.othersWaiting = rest(of: text, without: best.words).isEmpty
                    && !step.results.artistAlbums.isEmpty
            }
        }
        step.results.missing = loader.missing
        step.failure = loader.failure
        return step
    }

    /// The second half: the album and song search ("Other results"), a singer found from part of the words when
    /// the results confirm it, and the singer's albums put in order with what was found.
    /// Throws only when nothing could be read at all; otherwise `missing` names what is left out.
    static func finish(_ step: ArtistStep, cache: MusicBrainzCache = .shared,
                       onBusy: (@Sendable () -> Void)? = nil, fetch: Fetch? = nil,
                       onAlbums: (@Sendable (Results) -> Void)? = nil) async throws -> Results {
        var r = step.results
        r.othersWaiting = false
        let text = step.text
        guard !text.isEmpty else { return Results() }
        let loader = Loader(cache: cache, get: fetch ?? { try await musicBrainz($0, onBusy: onBusy) })
        let albums = (try await loader.load(searchURL(kind: "release-group", query: text), .albums)).map(parseReleaseGroups) ?? []
        let songsURL = searchURL(kind: "recording", query: text)
        // The album answer is shown at once when the song answer still has to be asked for (it may take a while
        // when MusicBrainz is busy); the songs then join below it.
        var early: Results?
        if let onAlbums, let songsURL, cache.data(for: songsURL) == nil, !albums.isEmpty || r.artist != nil {
            var first = r
            if first.artist == nil, let match = confirmed(step.partial, text: text, albums: albums, songs: []) {
                first.artist = match
                first.artistAlbums = try await loader.albums(of: match)
            }
            first = arranged(first, albums: albums, songs: [], text: text)
            first.missing = step.results.missing.union(loader.missing)
            early = first
            onAlbums(first)
        }
        let songs = (try await loader.load(songsURL, .songs)).map(parseRecordings) ?? []
        if let early {
            // Nothing already on screen moves: the singer found with the albums stays, the songs' albums join below.
            r.artist = early.artist
            r.artistAlbums = early.artistAlbums
        } else if r.artist == nil, let match = confirmed(step.partial, text: text, albums: albums, songs: songs) {
            r.artist = match
            r.artistAlbums = try await loader.albums(of: match)
        }
        r = arranged(r, albums: albums, songs: songs, text: text, keepArtistOrder: early != nil)
        if let early { r.others = stablyJoined(shown: early.others, final: r.others, artistAlbums: r.artistAlbums) }
        r.noSuchSinger = step.answered && r.artist == nil && !hasExactTitle(r.others, text: text)
        r.missing = step.results.missing.union(loader.missing)
        if r.candidates.isEmpty, !r.missing.isEmpty, let failure = loader.failure ?? step.failure { throw failure }
        return r
    }

    /// The singer's albums put in order with what was found, and "Other results" without them.
    private static func arranged(_ results: Results, albums: [CoverCandidate], songs: [CoverCandidate],
                                 text: String, keepArtistOrder: Bool = false) -> Results {
        var r = results
        if let artist = r.artist, !keepArtistOrder {
            r.artistAlbums = artistSection(r.artistAlbums, albums: albums, songs: songs, artist: artist,
                                           rest: rest(of: text, without: artist.words))
        }
        let shown = Set(r.artistAlbums.map(\.id))
        // Ranked in full first: the cap applies to what is left once the singer's albums are taken out.
        r.others = Array(ranked(albums: albums, songs: songs, query: text, artist: r.artist?.words, limit: .max)
            .filter { !shown.contains($0.id) }.prefix(maxResults))
        return r
    }

    /// The covers already shown keep their places; the new ones follow in their own order, each once,
    /// at most `maxResults`, and none that is in the singer's section.
    static func stablyJoined(shown: [CoverCandidate], final: [CoverCandidate],
                             artistAlbums: [CoverCandidate] = []) -> [CoverCandidate] {
        let inSection = Set(artistAlbums.map(\.id))
        return merge([shown, final].map { $0.filter { !inSection.contains($0.id) } }, limit: max(maxResults, shown.count))
    }

    /// Both halves. `others` also runs the album and song search when only a singer's name was searched.
    static func search(_ query: String, tags: [String] = [], others: Bool = false, cache: MusicBrainzCache = .shared,
                       onBusy: (@Sendable () -> Void)? = nil, fetch: Fetch? = nil) async throws -> Results {
        let step = try await findArtist(query, tags: tags, cache: cache, onBusy: onBusy, fetch: fetch)
        if step.results.othersWaiting, !others { return step.results }
        return try await finish(step, cache: cache, onBusy: onBusy, fetch: fetch)
    }

    /// Escapes + - && || ! ( ) { } [ ] ^ " ~ * ? : \ / so a name is searched as it is.
    static func luceneEscaped(_ text: String) -> String {
        let special = Set("+-&|!(){}[]^\"~*?:\\/")
        var out = ""
        for ch in text {
            if special.contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    /// True when the data is a real MusicBrainz list (not an error page or "busy" text). Only these are kept.
    static func isAnswer(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["release-groups"] is [Any] || object["recordings"] is [Any] || object["artists"] is [Any]
    }

    // MARK: Your own picture

    /// "Search the Web": DuckDuckGo images for "<words> album cover".
    static func webSearchURL(_ words: String) -> URL? {
        let w = cleanedWords(words)
        var components = URLComponents(string: "https://duckduckgo.com/")!
        components.queryItems = [URLQueryItem(name: "q", value: w.isEmpty ? "album cover" : w + " album cover"),
                                 URLQueryItem(name: "iax", value: "images"), URLQueryItem(name: "ia", value: "images")]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    /// A picture's web address found on the clipboard instead of the picture: only one https address with a host.
    static func pastedPictureURL(_ text: String?) -> URL? {
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty,
              !t.contains(where: \.isWhitespace),
              let url = URL(string: t), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// True for an answer that is a picture ("image/jpeg"…), not a web page.
    static func isPictureType(_ mimeType: String?) -> Bool {
        mimeType?.lowercased().hasPrefix("image/") ?? false
    }

    /// Loads a pasted picture address: https only, a picture only, at most `CoverStore.maxBytes`. nil when it isn't one.
    static func downloadPastedPicture(_ url: URL) async throws -> Data? {
        guard let safe = pastedPictureURL(url.absoluteString) else { return nil }
        let (data, type) = try await fetchFile(safe)
        guard let data, isPictureType(type) else { return nil }
        return data
    }

    /// Downloads a picture, refusing anything over `CoverStore.maxBytes`. nil for "not there" (404).
    static func download(_ url: URL) async throws -> Data? {
        try await fetchFile(url).data
    }

    /// A download and its type ("image/jpeg"). nil data for "not there" (404).
    private static func fetchFile(_ url: URL) async throws -> (data: Data?, type: String?) {
        let file: URL
        let response: URLResponse
        do {
            (file, response) = try await session.download(from: url)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw Failure.offline
        }
        defer { try? FileManager.default.removeItem(at: file) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return (nil, nil) }
        guard status == 200 else { throw Failure.busy }
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= CoverStore.maxBytes, let data = try? Data(contentsOf: file) else { throw Failure.badImage }
        return (data, response.mimeType)
    }

    /// The large picture for an album (1200 px, or 500 px when there is no large one).
    static func coverData(for candidate: CoverCandidate) async throws -> Data {
        for size in [1200, 500] {
            if let data = try await download(candidate.imageURL(size: size)) { return data }
        }
        throw Failure.badImage
    }

    /// What became of one tile's small picture.
    enum TileLoad: Equatable, Sendable {
        case picture(Data)
        /// The archive has no picture for this album (404): the tile is hidden.
        case notThere
        /// It didn't load (network, busy, a bad answer), even after trying again: the tile stays, "Tap to load".
        case failed
    }

    /// The small picture for a tile. Only a real 404 counts as "not there"; anything else is tried
    /// `tries` times in all with short pauses, then `.failed`.
    static func loadThumbnail(_ url: URL, tries: Int = 3, pause: TimeInterval = 1,
                              download: (URL) async throws -> Data? = { try await CoverSearch.download($0) })
        async throws -> TileLoad {
        for attempt in 0..<max(tries, 1) {
            do {
                guard let data = try await download(url) else { return .notThere }
                return .picture(data)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if attempt < tries - 1, pause > 0 {
                    try await Task.sleep(nanoseconds: UInt64(pause * Double(attempt + 1) * 1_000_000_000))
                }
            }
        }
        return .failed
    }
}

// MARK: - Kept MusicBrainz answers

/// Successful MusicBrainz answers, kept by their URL in memory and in Caches/MusicBrainz for 30 days, so the same
/// words give the same list and don't ask a busy server again. Errors are never kept (`CoverSearch.isAnswer`).
final class MusicBrainzCache: @unchecked Sendable {
    static let shared = MusicBrainzCache(directory: FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MusicBrainz", isDirectory: true))

    let directory: URL
    let maxAge: TimeInterval
    /// Most answers kept; the oldest go first.
    let maxEntries: Int
    private var memory: [String: (date: Date, data: Data)] = [:]
    private let lock = NSLock()

    init(directory: URL, maxAge: TimeInterval = 30 * 24 * 3600, maxEntries: Int = 300) {
        self.directory = directory
        self.maxAge = maxAge
        self.maxEntries = maxEntries
    }

    private func file(for url: URL) -> URL {
        let hash = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash + ".json")
    }

    /// The kept answer for this URL, if it is younger than `maxAge`.
    func data(for url: URL, now: Date = Date()) -> Data? {
        let key = url.absoluteString
        let file = file(for: url)
        if let kept = lock.withLock({ memory[key] }) {
            if now.timeIntervalSince(kept.date) < maxAge { return kept.data }
            forget(url)
            return nil
        }
        guard let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              let data = try? Data(contentsOf: file) else { return nil }
        guard now.timeIntervalSince(date) < maxAge else {
            forget(url)
            return nil
        }
        lock.withLock { memory[key] = (date, data) }
        return data
    }

    func store(_ data: Data, for url: URL, now: Date = Date()) {
        lock.withLock {
            memory[url.absoluteString] = (now, data)
            if memory.count > maxEntries, let oldest = memory.min(by: { $0.value.date < $1.value.date })?.key {
                memory.removeValue(forKey: oldest)
            }
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = file(for: url)
        guard SafeAtomicWriter.write(data, to: file, label: "MusicBrainz answer") else { return }
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        trimDisk()
    }

    private func forget(_ url: URL) {
        _ = lock.withLock { memory.removeValue(forKey: url.absoluteString) }
        try? FileManager.default.removeItem(at: file(for: url))
    }

    /// Keeps at most `maxEntries` files, removing the oldest.
    private func trimDisk() {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys),
              files.count > maxEntries else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast) }
        for (file, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - maxEntries) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}

// MARK: - Recent cover searches

/// The last few words the user typed and found covers with, shown as small buttons under the search field.
struct RecentCoverSearches {
    static let key = "coverSearch.recentWords"
    static let limit = 5
    var defaults: UserDefaults = .standard

    var all: [String] { defaults.stringArray(forKey: Self.key) ?? [] }

    /// Puts these words first (once, whatever their case), keeping at most `limit`.
    func add(_ words: String) {
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let key = CoverSearch.comparable(text)
        let list = [text] + all.filter { CoverSearch.comparable($0) != key && !$0.isEmpty }
        defaults.set(Array(list.prefix(Self.limit)), forKey: Self.key)
    }

    func clear() { defaults.removeObject(forKey: Self.key) }
}
