import CryptoKit
import Foundation

/// Synced lyrics from LRCLIB (lrclib.net), a free, open lyrics database with no account or key.
/// Used only when "Find Lyrics Online" is on in Settings, and only for songs with no .lrc file and no lyrics
/// in their tags. What it sends: the song's artist, title, album and length (or, for a song without tags,
/// its cleaned-up file name). Results are kept in the app (Application Support/Lyrics Cache), so each song is
/// looked up once and then works offline.
enum OnlineLyrics {
    /// A song LRCLIB has no (synced) lyrics for is asked again after this many days (or at once with Try Again).
    /// Plain lyrics found automatically are also checked again after this long, in case someone has timed them.
    private static let recheckDays: Double = 7
    /// Automatic lookups use synced lyrics when LRCLIB's version is at most this many seconds longer or shorter,
    /// closest length first. A hi-res or CD master often has a few seconds more fade-out or silence; the start
    /// lines up anyway, and Adjust Timing fixes the rest. A real other edit (remix, radio edit) is further off.
    static let syncTolerance: Double = 15

    /// One LRCLIB entry, as shown in Search LRCLIB.
    struct Match: Decodable, Identifiable, Hashable {
        var id: Int
        var trackName: String?
        var artistName: String?
        var albumName: String?
        var duration: Double?
        var instrumental: Bool?
        var plainLyrics: String?
        var syncedLyrics: String?

        var hasSynced: Bool { syncedLyrics?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
        var hasPlain: Bool { plainLyrics?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
        var hasLyrics: Bool { instrumental != true && (hasSynced || hasPlain) }

        func lengthDifference(to seconds: Double) -> Double {
            guard let duration, seconds > 0 else { return .greatestFiniteMagnitude }
            return abs(duration - seconds)
        }

        /// Picked by hand in Search LRCLIB: synced whenever this entry has them (you chose this version).
        var pickedText: String? {
            guard hasLyrics else { return nil }
            return hasSynced ? syncedLyrics : plainLyrics
        }

        /// Synced lyrics when the lengths match, otherwise plain lyrics (never wrongly timed ones).
        func text(forLength seconds: Double) -> String? {
            guard hasLyrics else { return nil }
            if hasSynced, lengthDifference(to: seconds) <= OnlineLyrics.syncTolerance { return syncedLyrics }
            if hasPlain { return plainLyrics }
            return syncedLyrics.map(OnlineLyrics.plainText(fromSynced:))
        }
    }

    static var cacheFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Lyrics Cache", isDirectory: true)
    }

    /// True when the text has LRC times ("[01:23.45]"), so it can follow the song.
    static func isSynced(_ text: String) -> Bool {
        text.range(of: #"\[\d{1,3}:\d{2}"#, options: .regularExpression) != nil
    }

    /// The song's lyrics were picked by hand in Search LRCLIB: they are kept as they are, never replaced
    /// by an automatic lookup, and shown even over a .lrc file or the tags.
    static func isPicked(_ track: Track) -> Bool {
        FileManager.default.fileExists(atPath: pickedURL(track).path)
    }

    /// Lyrics saved earlier; "" when LRCLIB recently had none; nil when the song should be looked up.
    /// Plain lyrics found automatically count as not looked up when `syncedOnly` is on, and are looked up
    /// again after a week either way, in case a synced version has been added.
    static func cached(for track: Track, syncedOnly: Bool) -> String? {
        if let data = try? Data(contentsOf: foundURL(track)), let text = String(data: data, encoding: .utf8) {
            if isPicked(track) || isSynced(text) { return text }
            if !syncedOnly, let age = age(of: foundURL(track)), age < recheckDays * 86_400 { return text }
        }
        // Removed by hand: never looked up again automatically (Try Again or Search LRCLIB… still work).
        if FileManager.default.fileExists(atPath: offURL(track).path) { return "" }
        if let age = age(of: missURL(track)), age < recheckDays * 86_400 { return "" }
        return nil
    }

    /// Plain lyrics kept from an earlier lookup, used when a new lookup can't reach LRCLIB.
    static func stalePlain(for track: Track) -> String? {
        guard let data = try? Data(contentsOf: foundURL(track)), let text = String(data: data, encoding: .utf8),
              !text.isEmpty else { return nil }
        return text
    }

    private static func age(of url: URL) -> TimeInterval? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attrs[.modificationDate] as? Date else { return nil }
        return Date().timeIntervalSince(date)
    }

    /// Forgets this song's saved result, so the next look asks LRCLIB again (Try Again).
    static func forget(_ track: Track) {
        try? FileManager.default.removeItem(at: foundURL(track))
        try? FileManager.default.removeItem(at: missURL(track))
        try? FileManager.default.removeItem(at: offURL(track))
        try? FileManager.default.removeItem(at: pickedURL(track))
    }

    /// Remove Lyrics: deletes this song's online lyrics and stops the automatic lookup for it,
    /// so the same wrong lyrics don't come straight back.
    static func remove(for track: Track) {
        try? FileManager.default.removeItem(at: foundURL(track))
        try? FileManager.default.removeItem(at: pickedURL(track))
        SafeAtomicWriter.write(Data(), to: offURL(track), label: "lyrics opt-out marker", allowEmpty: true)
    }

    /// Deletes what the automatic lookup saved. Lyrics picked by hand in Search LRCLIB (.picked and its .lrc) and
    /// Remove Lyrics choices (.off) are the user's own, so they stay.
    static func clearCache() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: cacheFolder, includingPropertiesForKeys: nil) else { return }
        let picked = Set(files.filter { $0.pathExtension == "picked" }.map { $0.deletingPathExtension().lastPathComponent })
        for file in files {
            switch file.pathExtension {
            case "picked", "off": continue
            case "lrc" where picked.contains(file.deletingPathExtension().lastPathComponent): continue
            default: try? fm.removeItem(at: file)
            }
        }
    }

    /// Asks LRCLIB. Returns the lyrics text, "" when it has none, nil on a network error.
    /// With `syncedOnly`, plain lyrics are not kept: the song counts as not found and is asked again in a week.
    static func fetch(for track: Track, syncedOnly: Bool) async -> String? {
        let length = track.duration
        let title = nonEmpty(track.title)
        let artist = nonEmpty(track.artist) ?? nonEmpty(track.albumArtist)
        // Plain lyrics found on the way are kept, but the later searches still look for a synced version.
        var plainFallback: String?

        if let title, let artist {
            // 1. Exact lookup by artist, title, album and length.
            var items = [
                URLQueryItem(name: "artist_name", value: artist),
                URLQueryItem(name: "track_name", value: title),
            ]
            if length > 0 { items.append(URLQueryItem(name: "duration", value: String(Int(length.rounded())))) }
            if let album = nonEmpty(track.album) { items.append(URLQueryItem(name: "album_name", value: album)) }
            switch await request("get", items) {
            case .failure: return nil
            case .success(let data):
                if let data, let match = try? JSONDecoder().decode(Match.self, from: data),
                   let found = pick([match], length: length) {
                    if found.synced { return store(found.text, for: track) }
                    plainFallback = plainFallback ?? found.text
                }
            }

            // 2. Searches, from strict to loose, until one finds anything:
            //    the tags as they are; then without "(Remastered)", "- Single Version", "feat. …", track numbers;
            //    then as free text.
            let cleanTitle = cleaned(title)
            let cleanArtist = cleanedArtist(artist)
            var searches: [[URLQueryItem]] = []
            // Skip repeating the exact same artist+title query when step 1 didn't narrow by album or length.
            if length > 0 || nonEmpty(track.album) != nil {
                searches.append([URLQueryItem(name: "artist_name", value: artist),
                                 URLQueryItem(name: "track_name", value: title)])
            }
            if cleanTitle != title || cleanArtist != artist {
                searches.append([URLQueryItem(name: "artist_name", value: cleanArtist),
                                 URLQueryItem(name: "track_name", value: cleanTitle)])
            }
            searches.append([URLQueryItem(name: "q", value: cleanArtist + " " + cleanTitle)])
            searches.append([URLQueryItem(name: "track_name", value: cleanTitle)])
            for items in searches {
                switch await request("search", items) {
                case .failure:
                    // Show the plain lyrics already found. Dated as due, so the next look searches for synced ones again.
                    guard !syncedOnly, let plainFallback else { return nil }
                    _ = store(plainFallback, for: track)
                    try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)],
                                                           ofItemAtPath: foundURL(track).path)
                    return plainFallback
                case .success(let data):
                    let matches = decodeList(data)
                    // Single-field queries (`track_name` or free-text `q`) can return another artist's song.
                    let needsArtistCheck = items.count == 1 && (items[0].name == "track_name" || items[0].name == "q")
                    let usable = needsArtistCheck ? matches.filter { sameArtist($0.artistName, cleanArtist) } : matches
                    if let found = pick(usable, length: length) {
                        if found.synced { return store(found.text, for: track) }
                        plainFallback = plainFallback ?? found.text
                    }
                }
            }
        } else {
            // No title or artist tags: search with the file name, e.g. "01 Kiss from a Rose (Seal).flac".
            let stem = ((track.fileName as NSString).deletingPathExtension).replacingOccurrences(of: "_", with: " ")
            let query = cleaned(stem, isFileName: true)
            guard !query.isEmpty else { rememberMiss(track); return "" }
            switch await request("search", [URLQueryItem(name: "q", value: query)]) {
            case .failure: return nil
            case .success(let data):
                if let found = pick(decodeList(data), length: length) {
                    if found.synced { return store(found.text, for: track) }
                    plainFallback = found.text
                }
            }
        }
        if let plainFallback {
            _ = store(plainFallback, for: track)
            if !syncedOnly { return plainFallback }
            // Keep plain lyrics on disk in case Synced Online Lyrics Only is later switched off,
            // while still waiting recheckDays before asking LRCLIB again for synced ones.
            rememberMiss(track)
            return ""
        }
        // Truly nothing found on LRCLIB: clear any stale cached file and ask again in a week.
        try? FileManager.default.removeItem(at: foundURL(track))
        rememberMiss(track)
        return ""
    }

    /// Free-text search for the Search LRCLIB screen. nil on a network error.
    static func search(_ query: String) async -> [Match]? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        switch await request("search", [URLQueryItem(name: "q", value: q)]) {
        case .failure: return nil
        case .success(let data): return decodeList(data).filter(\.hasLyrics)
        }
    }

    /// Saves the entry picked in Search LRCLIB for this song: synced whenever it has them, and marked as
    /// picked so it is shown before a .lrc file or the tags and never replaced automatically.
    static func save(_ match: Match, for track: Track) {
        guard let text = match.pickedText else { return }
        _ = store(text, for: track)
        SafeAtomicWriter.write(Data(), to: pickedURL(track), label: "picked lyrics marker", allowEmpty: true)
    }

    /// Stands for a song that plays on the iPhone, so lyrics picked on the Mac or iPad can be kept for it there.
    /// The file itself isn't here: only the names and the length are used.
    static func mirroredSong(title: String, artist: String, album: String, duration: Double) -> Track {
        var song = Track(relativePath: "mirror:\(artist)/\(title)", fileSize: 0, modified: .distantPast,
                         duration: duration, sampleRate: 0, channels: 2, formatName: "")
        song.title = title
        song.artist = artist
        song.album = album
        return song
    }

    /// A starting query for Search LRCLIB: "Artist Title" without version notes, or the cleaned file name.
    static func suggestedQuery(for track: Track) -> String {
        if let title = nonEmpty(track.title) {
            let artist = nonEmpty(track.artist) ?? nonEmpty(track.albumArtist)
            return [artist.map(cleanedArtist), cleaned(title)].compactMap { $0 }.joined(separator: " ")
        }
        return cleaned(((track.fileName as NSString).deletingPathExtension).replacingOccurrences(of: "_", with: " "),
                       isFileName: true)
    }

    // MARK: - Cleaning

    /// "09. Kiss from a Rose (Remastered) - Single Version feat. X" → "Kiss from a Rose".
    /// A bare leading number ("01 Song") is only taken off file names, so "7 Rings" keeps its 7.
    static func cleaned(_ text: String, isFileName: Bool = false) -> String {
        var s = text
        if isFileName {
            s = s.replacingOccurrences(of: #"^\s*\d{1,3}\s+"#, with: "", options: .regularExpression)
            // In a file name, brackets often hold the artist: "Kiss from a Rose (Seal)". Drop only version or
            // format notes, and turn other brackets into spaces so the name stays in the search.
            s = s.replacingOccurrences(
                of: #"(?i)\s*[\(\[（【][^\)\]）】]*(remaster|remix|mix|live|edit|version|mono|stereo|bonus|demo|flac|wav|alac|dsd|hi-?res|\d+\s*-?\s*bit|\d+(\.\d+)?\s*khz)[^\)\]）】]*[\)\]）】]"#,
                with: "", options: .regularExpression)
            s = s.replacingOccurrences(of: #"[\(\)\[\]（）【】]"#, with: " ", options: .regularExpression)
        }
        let patterns = [
            #"^\s*\d{1,3}\s*[.\-_)]\s*"#,                        // leading track number: "09." "3 -" "01_"
            #"\s*[\(\[（【][^\)\]）】]*[\)\]）】]"#,               // (…) […] （…） 【…】
            #"(?i)\s+[-–—]\s+.*\b(remaster|version|edit|mix|live|mono|stereo|bonus|demo|acoustic)\w*.*$"#,
            #"(?i)\s+(feat\.?|ft\.|featuring)\s+.*$"#,
        ]
        for p in patterns {
            s = s.replacingOccurrences(of: p, with: "", options: .regularExpression)
        }
        s = s.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : s
    }

    /// "Seal feat. X" → "Seal".
    static func cleanedArtist(_ text: String) -> String {
        let s = text.replacingOccurrences(of: #"(?i)\s+(feat\.?|ft\.|featuring)\s+.*$"#, with: "",
                                          options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? text : s
    }

    /// "[00:12.34]Hello <00:12.50>world" → "Hello world".
    static func plainText(fromSynced text: String) -> String {
        text.components(separatedBy: .newlines)
            .map {
                $0.replacingOccurrences(of: #"\[[^\]]*\]|<[^>]*>"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Private

    private static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    private static func comparable(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping.lowercased().filter { !$0.isWhitespace }
    }

    private static func sameArtist(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        let x = comparable(a), y = comparable(b)
        guard !x.isEmpty && !y.isEmpty else { return false }
        if x == y { return true }
        guard min(x.count, y.count) >= 4 else { return false }
        return x.contains(y) || y.contains(x)
    }

    private static func decodeList(_ data: Data?) -> [Match] {
        data.flatMap { try? JSONDecoder().decode([Match].self, from: $0) } ?? []
    }

    /// Closest length first: synced lyrics within the tolerance, otherwise the closest entry's plain lyrics.
    private static func pick(_ matches: [Match], length: Double) -> (text: String, synced: Bool)? {
        let usable = matches.filter(\.hasLyrics).sorted { $0.lengthDifference(to: length) < $1.lengthDifference(to: length) }
        if let synced = usable.first(where: { $0.hasSynced && $0.lengthDifference(to: length) <= syncTolerance }),
           let text = synced.syncedLyrics {
            return (text, true)
        }
        guard let text = usable.first?.text(forLength: length) else { return nil }
        return (text, false)
    }

    static func cacheKey(for track: Track) -> String { cacheKey(forPath: track.relativePath) }

    static func cacheKey(forPath path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func foundURL(_ track: Track) -> URL { cacheFolder.appendingPathComponent(cacheKey(for: track) + ".lrc") }
    private static func missURL(_ track: Track) -> URL { cacheFolder.appendingPathComponent(cacheKey(for: track) + ".none") }
    private static func offURL(_ track: Track) -> URL { cacheFolder.appendingPathComponent(cacheKey(for: track) + ".off") }
    private static func pickedURL(_ track: Track) -> URL { cacheFolder.appendingPathComponent(cacheKey(for: track) + ".picked") }

    private enum FetchError: Error { case network }

    /// `.success(nil)` for "not found" (404), `.failure` for anything that should be tried again later.
    private static func request(_ endpoint: String, _ items: [URLQueryItem]) async -> Result<Data?, FetchError> {
        var components = URLComponents(string: "https://lrclib.net/api/" + endpoint)!
        components.queryItems = items
        guard let url = components.url else { return .success(nil) }
        var req = URLRequest(url: url, timeoutInterval: 12)
        // LRCLIB asks apps to name themselves. No personal details are sent.
        req.setValue("HiResPlayer (personal iOS app)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404 { return .success(nil) }
            guard status == 200 else { return .failure(.network) }
            return .success(data)
        } catch {
            return .failure(.network)
        }
    }

    private static func store(_ text: String, for track: Track) -> String {
        SafeAtomicWriter.write(Data(text.utf8), to: foundURL(track), label: "cached lyrics", allowEmpty: true)
        try? FileManager.default.removeItem(at: missURL(track))
        try? FileManager.default.removeItem(at: offURL(track))
        return text
    }

    private static func rememberMiss(_ track: Track) {
        SafeAtomicWriter.write(Data(), to: missURL(track), label: "lyrics miss marker", allowEmpty: true)
    }
}

extension LyricsLoader {
    /// Lyrics from LRCLIB, from the app's cache when the song was looked up before.
    /// These belong to the song itself, so a CUE track's lyrics are used as they are (no cutting).
    static func loadOnline(for track: Track, syncedOnly: Bool) async -> Lyrics? {
        let text: String
        if let cached = OnlineLyrics.cached(for: track, syncedOnly: syncedOnly) {
            text = cached
        } else if let fetched = await OnlineLyrics.fetch(for: track, syncedOnly: syncedOnly) {
            text = fetched
        } else if !syncedOnly, let old = OnlineLyrics.stalePlain(for: track) {
            text = old  // offline: keep showing the plain lyrics found before
        } else {
            return nil
        }
        guard !text.isEmpty else { return nil }
        return LRCParser.parse(text, source: "LRCLIB")
    }

    /// Lyrics picked by hand in Search LRCLIB. They come before a .lrc file and the tags.
    static func loadPicked(for track: Track) -> Lyrics? {
        guard OnlineLyrics.isPicked(track), let text = OnlineLyrics.cached(for: track, syncedOnly: false),
              !text.isEmpty else { return nil }
        return LRCParser.parse(text, source: "LRCLIB")
    }
}
