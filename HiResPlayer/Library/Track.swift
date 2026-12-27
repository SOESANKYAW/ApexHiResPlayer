import Foundation

/// One audio file in the library (cached in Application Support/library.json).
struct Track: Codable, Identifiable, Hashable {
    /// Path relative to the app's Documents folder; also the identity of the track.
    var id: String { relativePath }
    var relativePath: String
    var fileSize: Int64
    var modified: Date

    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var genre: String?
    var year: String?
    var trackNumber: Int?
    var discNumber: Int?
    var composer: String?

    var duration: Double
    /// Sample rate in Hz. For DSD this is the 1-bit rate (2 822 400 for DSD64).
    var sampleRate: Double
    var bitDepth: Int?
    var channels: Int
    var formatName: String
    var bitrate: Double?
    /// DTS surround inside a WAV ("DTS CD" rip): the stream's codec and layout, e.g. "DTS-ES 6.1".
    /// Empty = checked, not DTS. Nil = not checked yet (non-WAV files, or a library cache from before DTS support).
    var dtsCodec: String? = nil

    var rgTrackGain: Double?
    var rgTrackPeak: Double?
    var rgAlbumGain: Double?
    var rgAlbumPeak: Double?

    var artworkKey: String?

    // MARK: CUE sheets (one big album file split into tracks)

    /// For a CUE track: the audio file it plays, relative to Documents. `relativePath` is then "<sheet>.cue#<n>".
    var audioPath: String?
    /// For a CUE track: start and end (nil = end of file) in seconds inside `audioPath`.
    var cueStart: Double?
    var cueEnd: Double?
    /// True for an album file that a CUE sheet splits; it is kept in the cache but not listed.
    var hiddenByCue: Bool?
    /// Pre-normalized lowercase token string for instant (< 15 ms) multi-thousand-track search.
    var searchKey: String?

    // MARK: Derived

    static let directStreamPrefix = "tmp-direct:"

    var isCueTrack: Bool { audioPath != nil }
    /// The file on disk that holds the audio.
    var filePath: String { audioPath ?? relativePath }
    var isExternalLinked: Bool { filePath.hasPrefix("ext:") }
    var url: URL {
        if filePath.hasPrefix(Track.directStreamPrefix) {
            let name = String(filePath.dropFirst(Track.directStreamPrefix.count))
            return CompanionSyncService.directCacheDirectory.appendingPathComponent(name)
        }
        if let extURL = ExternalFolderStore.shared.resolveExtPath(filePath) {
            return extURL
        }
        return LibraryStore.musicRoot.appendingPathComponent(filePath)
    }
    var fileExtension: String { (filePath as NSString).pathExtension.lowercased() }
    var fileName: String { (filePath as NSString).lastPathComponent }
    var folderPath: String { (filePath as NSString).deletingLastPathComponent }

    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        return Myanmar.fixed((fileName as NSString).deletingPathExtension)
    }
    var displayArtist: String { nonEmpty(artist) ?? nonEmpty(albumArtist) ?? "Unknown Artist" }
    /// The album tag, or the folder's name. A song at the top of a linked folder uses that folder's own name
    /// (its path there is only "ext:<UUID>").
    var displayAlbum: String {
        if let album = nonEmpty(album) { return album }
        if folderPath.isEmpty { return "Unknown Album" }
        if folderPath.hasPrefix("ext:"), !folderPath.contains("/") {
            return ExternalFolderStore.shared.linkedFolderName(forPath: folderPath) ?? "Unknown Album"
        }
        return (folderPath as NSString).lastPathComponent
    }

    /// The folder as people know it: a linked folder's "ext:<UUID>" start is shown as its name.
    var displayFolderPath: String {
        guard folderPath.hasPrefix("ext:") else { return folderPath }
        let root = folderPath.split(separator: "/", maxSplits: 1).map(String.init)
        let name = ExternalFolderStore.shared.linkedFolderName(forPath: root[0]) ?? "Linked Folder"
        return root.count > 1 ? name + "/" + root[1] : name
    }
    var displayAlbumArtist: String { nonEmpty(albumArtist) ?? nonEmpty(artist) ?? "Unknown Artist" }

    var isDSD: Bool { fileExtension == "dsf" || fileExtension == "dff" }
    /// A WAV that holds lossy DTS surround, decoded by the app (never lossless or bit-perfect).
    var isDTS: Bool { !(dtsCodec ?? "").isEmpty }
    var isWAV: Bool { fileExtension == "wav" || fileExtension == "wave" }

    var isLossless: Bool {
        if isDTS { return false }
        switch fileExtension {
        case "flac", "wav", "wave", "aif", "aiff", "aifc", "ape", "wv", "tta", "shn", "dsf", "dff", "caf", "oga":
            return true
        case "m4a", "mp4", "alac":
            let f = formatName.lowercased()
            return f.contains("lossless") || f.contains("alac") || bitDepth != nil
        default:
            return false
        }
    }

    var isHiRes: Bool { isDSD || (isLossless && ((bitDepth ?? 16) > 16 || sampleRate > 48_000)) }

    /// "DSD128", "Hi-Res Lossless", "Lossless", "MP3"...
    var qualityLabel: String {
        if isDSD { return Track.dsdName(sampleRate) }
        if isDTS { return "DTS" }
        if isHiRes { return "Hi-Res Lossless" }
        if isLossless { return "Lossless" }
        return fileExtension.uppercased()
    }

    /// "24-bit / 96 kHz FLAC", "DSD64 2.8 MHz", "320 kbps MP3"
    var formatDetail: String {
        if isDSD {
            return "\(Track.dsdName(sampleRate)) · \(String(format: "%.1f", sampleRate / 1_000_000)) MHz · \(fileExtension.uppercased())"
        }
        if let dtsCodec, isDTS {
            return "\(dtsCodec) · \(Track.rateString(sampleRate)) · \(formatShortName)"
        }
        var parts: [String] = []
        if isLossless {
            if let bitDepth { parts.append("\(bitDepth)-bit") }
            parts.append(Track.rateString(sampleRate))
        } else {
            if let bitrate, bitrate > 0 { parts.append("\(Int(bitrate.rounded())) kbps") }
            parts.append(Track.rateString(sampleRate))
        }
        parts.append(formatShortName)
        return parts.joined(separator: " · ")
    }

    var formatShortName: String {
        switch fileExtension {
        case "m4a", "mp4": return isLossless ? "ALAC" : "AAC"
        case "aif", "aiff", "aifc": return "AIFF"
        case "wav", "wave": return "WAV"
        case "wv": return "WavPack"
        case "ape": return "APE"
        default: return fileExtension.uppercased()
        }
    }

    static func dsdName(_ rate: Double) -> String {
        let multiple = Int((rate / 44_100).rounded())
        if multiple > 0, rate.truncatingRemainder(dividingBy: 44_100) == 0 { return "DSD\(multiple)" }
        let m48 = Int((rate / 48_000).rounded())
        return "DSD\(m48)"
    }

    static func rateString(_ rate: Double) -> String {
        if rate <= 0 { return "?" }
        let k = rate / 1000
        if k.rounded() == k { return "\(Int(k)) kHz" }
        return String(format: "%.1f kHz", k)
    }

    private func nonEmpty(_ s: String?) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        return s
    }

    mutating func rebuildSearchKey() {
        searchKey = "\(displayTitle) \(displayArtist) \(displayAlbum) \(fileName)"
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    func matchesNormalizedQuery(_ foldedQuery: String) -> Bool {
        if let searchKey {
            return searchKey.contains(foldedQuery)
        }
        let fallback = "\(displayTitle) \(displayArtist) \(displayAlbum)"
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return fallback.contains(foldedQuery)
    }
}

struct Album: Identifiable, Hashable {
    let id: String
    let title: String
    let artist: String
    let tracks: [Track]
    let searchKey: String

    init(id: String, title: String, artist: String, tracks: [Track]) {
        self.id = id
        self.title = title
        self.artist = artist
        self.tracks = tracks
        self.searchKey = "\(title) \(artist)".folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    var artworkKey: String? { tracks.first(where: { $0.artworkKey != nil })?.artworkKey }
    var year: String? { tracks.compactMap { $0.year }.first.map { String($0.prefix(4)) } }
    var genre: String? { tracks.compactMap { $0.genre }.first }
    var duration: Double { tracks.reduce(0) { $0 + $1.duration } }

    /// Best quality in the album, e.g. "Hi-Res Lossless".
    var qualityLabel: String {
        if let t = tracks.first(where: { $0.isDSD }) { return t.qualityLabel }
        if tracks.contains(where: { $0.isHiRes }) { return "Hi-Res Lossless" }
        if tracks.allSatisfy({ $0.isLossless }) { return "Lossless" }
        return tracks.first?.formatShortName ?? ""
    }

    var formatSummary: String {
        guard let best = tracks.max(by: { ($0.sampleRate, $0.bitDepth ?? 0) < ($1.sampleRate, $1.bitDepth ?? 0) }) else { return "" }
        return best.formatDetail
    }
}

struct Artist: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let albums: [Album]
    let searchKey: String

    init(name: String, albums: [Album]) {
        self.name = name
        self.albums = albums
        self.searchKey = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    var trackCount: Int { albums.reduce(0) { $0 + $1.tracks.count } }
    var artworkKey: String? { albums.first(where: { $0.artworkKey != nil })?.artworkKey }
}
