import Foundation

/// Pure search model for the Settings screen: a keyword table keyed by stable row ids
/// plus a case- and diacritic-insensitive whole-word / prefix matcher.
/// SettingsView asks it which rows and sections to show while a query is active.
enum SettingsSearch {

    enum Section: String, CaseIterable {
        case sound, music, connect, lyrics, advanced, about

        /// The visible section header, also searchable (e.g. "lyrics", "advanced").
        var title: String {
            switch self {
            case .sound: return "Sound"
            case .music: return "Music"
            case .connect: return "Hi-Res Connect"
            case .lyrics: return "Lyrics & Look"
            case .advanced: return "Advanced"
            case .about: return "More"
            }
        }
    }

    struct Entry {
        let id: String
        let section: Section
        let title: String
        let keywords: [String]
    }

    /// Stable row ids used by SettingsView.
    enum ID {
        static let pureSound = "sound.pureSound"
        static let equalizer = "sound.equalizer"
        static let replayGain = "sound.replayGain"
        static let scanLoudness = "sound.scanLoudness"
        static let adaptiveLoudness = "sound.adaptiveLoudness"
        static let wifiTransfer = "music.wifiTransfer"
        static let linkFolder = "music.linkFolder"
        static let backup = "music.backup"
        static let hiResSync = "connect.hiResSync"
        static let macMirror = "connect.macMirror"
        static let iPadStandby = "connect.iPadStandby"
        static let lockScreenWhileSending = "connect.lockScreenWhileSending"
        static let onlineLyrics = "lyrics.onlineLyrics"
        static let nowPlayingBackground = "lyrics.nowPlayingBackground"
        static let signalPath = "advanced.signalPath"
        static let transmitter = "advanced.transmitter"
        static let bitPerfectAlert = "advanced.bitPerfectAlert"
        static let matchSampleRate = "advanced.matchSampleRate"
        static let wirelessHeadroom = "advanced.wirelessHeadroom"
        static let upsampling = "advanced.upsampling"
        static let hogMode = "advanced.hogMode"
        static let longFormAudio = "advanced.longFormAudio"
        static let dsdPlayback = "advanced.dsdPlayback"
        static let dsdPCMRate = "advanced.dsdPCMRate"
        static let dsdGain = "advanced.dsdGain"
        static let ultrasonicFilter = "advanced.ultrasonicFilter"
        static let rescan = "advanced.rescan"
        static let spotlight = "advanced.spotlight"
        static let landscape = "advanced.landscape"
        static let testTones = "advanced.testTones"
        static let resetDefaults = "advanced.reset"
        static let signingExpiry = "about.signingExpiry"
        static let about = "about.page"
    }

    static let entries: [Entry] = [
        // Sound
        Entry(id: ID.pureSound, section: .sound, title: "Pure Sound",
              keywords: ["original", "untouched", "unchanged", "direct", "bypass", "bit-perfect", "bitperfect", "lossless"]),
        Entry(id: ID.equalizer, section: .sound, title: "Equalizer",
              keywords: ["eq", "bass", "treble", "tone", "presets", "parametric", "headphone profile"]),
        Entry(id: ID.replayGain, section: .sound, title: "Equal Loudness",
              keywords: ["replaygain", "replay gain", "volume levelling", "normalize", "normalise", "level",
                         "pre-amp", "preamp", "untagged", "prevent clipping"]),
        Entry(id: ID.scanLoudness, section: .sound, title: "Scan Loudness",
              keywords: ["lufs", "ebu r128", "measure", "analyze", "analyse", "replaygain", "volume"]),
        Entry(id: ID.adaptiveLoudness, section: .sound, title: "Adaptive Loudness",
              keywords: ["iso 226", "quiet", "low volume", "bass", "hearing", "equal loudness"]),

        // Music
        Entry(id: ID.wifiTransfer, section: .music, title: "Wi-Fi Transfer",
              keywords: ["wifi", "import", "upload", "computer", "browser", "add music"]),
        Entry(id: ID.linkFolder, section: .music, title: "Link Music Folder",
              keywords: ["linked folders", "in-place", "no copy", "external drive", "import", "flac", "dsd", "cue",
                         "unlink", "remove"]),
        Entry(id: ID.backup, section: .music, title: "Back Up & Restore",
              keywords: ["backup", "export", "transfer", "playlists", "favourites", "favorites", "covers", "undo", "new phone"]),

        // Hi-Res Connect
        // The Multi-Room Sync Offset is set in the Hi-Res Connect sheet, so a search for it leads there.
        Entry(id: ID.hiResSync, section: .connect, title: "Hi-Res Connect",
              keywords: ["connection", "reconnect", "restart", "mac", "ipad", "iphone", "companion", "network", "sync",
                         "hi-res sync", "multi-room", "multiroom", "speakers", "party", "group",
                         "multi-room sync offset", "offset", "delay", "latency", "lip sync", "ms", "ahead", "behind"]),
        Entry(id: ID.macMirror, section: .connect, title: "Open the Player When iPhone Plays",
              keywords: ["auto-open", "mirror", "mac", "ipad", "companion", "receiver", "screen"]),
        Entry(id: ID.iPadStandby, section: .connect, title: "Keep Ready in Background",
              keywords: ["standby", "ipad", "battery", "sleep", "screen locked"]),
        Entry(id: ID.lockScreenWhileSending, section: .connect, title: "Lock Screen Controls While Sending",
              keywords: ["airpods", "control center", "now playing", "mac", "ipad", "send"]),

        // Lyrics & Look
        Entry(id: ID.onlineLyrics, section: .lyrics, title: "Find Lyrics Online",
              keywords: ["lrclib", "lrc", "karaoke", "zawgyi", "words", "synced lyrics only", "save lrc files",
                         "clear cached lyrics", "cache"]),
        Entry(id: ID.nowPlayingBackground, section: .lyrics, title: "Player Background",
              keywords: ["now playing", "colour", "color", "gradient", "blurred artwork", "theme", "appearance"]),

        // Advanced
        Entry(id: ID.signalPath, section: .advanced, title: "Signal Path",
              keywords: ["current output", "output rate", "device type", "route", "headphones", "speaker", "dac",
                         "bit-perfect", "bitperfect", "hz", "khz", "sample rate"]),
        Entry(id: ID.transmitter, section: .advanced, title: "Bluetooth Transmitter (USB)",
              keywords: ["dongle", "wireless", "dac"]),
        Entry(id: ID.bitPerfectAlert, section: .advanced, title: "Notify When Bit-perfect",
              keywords: ["bitperfect", "notification", "alert", "dac", "lossless"]),
        Entry(id: ID.matchSampleRate, section: .advanced, title: "Match Output Sample Rate",
              keywords: ["dac", "bit-perfect", "bitperfect", "hz", "khz", "usb", "resample", "frequency"]),
        Entry(id: ID.wirelessHeadroom, section: .advanced, title: "Wireless Headroom (-1 dB)",
              keywords: ["bluetooth", "airpods", "clipping", "distortion", "headphones"]),
        Entry(id: ID.upsampling, section: .advanced, title: "PCM Upsampling",
              keywords: ["upsample", "oversampling", "resample", "src", "max upsampling rate", "khz", "dac"]),
        Entry(id: ID.hogMode, section: .advanced, title: "Exclusive Mac DAC Mode (Hog Mode)",
              keywords: ["exclusive", "mac", "bit-perfect", "bitperfect", "usb"]),
        Entry(id: ID.longFormAudio, section: .advanced, title: "Long-form Audio Session Policy",
              keywords: ["airplay", "lock screen", "usb dac", "routing"]),
        Entry(id: ID.dsdPlayback, section: .advanced, title: "DSD Playback",
              keywords: ["dop", "sacd", "dsf", "dff", "native", "1-bit"]),
        Entry(id: ID.dsdPCMRate, section: .advanced, title: "PCM Rate for DSD",
              keywords: ["sacd", "dsf", "dff", "khz", "conversion"]),
        Entry(id: ID.dsdGain, section: .advanced, title: "DSD to PCM Gain",
              keywords: ["sacd", "dsf", "dff", "volume", "db", "louder", "auto", "clipping", "distortion"]),
        Entry(id: ID.ultrasonicFilter, section: .advanced, title: "50 kHz Ultrasonic Filter",
              keywords: ["dsd", "sacd", "noise", "low-pass", "lowpass", "scarlet book"]),
        Entry(id: ID.rescan, section: .advanced, title: "Rescan Library",
              keywords: ["refresh", "reload", "update", "scan", "missing songs"]),
        Entry(id: ID.spotlight, section: .advanced, title: "Show Songs in Spotlight",
              keywords: ["siri", "home screen", "find", "index", "suggestions", "privacy"]),
        Entry(id: ID.landscape, section: .advanced, title: "Allow Landscape Orientation",
              keywords: ["rotate", "rotation", "sideways", "portrait"]),
        Entry(id: ID.testTones, section: .advanced, title: "Create 1 kHz DAC Test Tones",
              keywords: ["sine", "calibration", "1khz", "check"]),
        Entry(id: ID.resetDefaults, section: .advanced, title: "Reset to Recommended Defaults",
              keywords: ["restore", "factory", "golden", "undo", "start over"]),

        // More
        // Only when the signing expiry is known.
        Entry(id: ID.signingExpiry, section: .about, title: "App Works Until",
              keywords: ["free apple id", "expiry", "expire", "renew", "signing", "7 days"]),
        // One row that opens the About page; what the page shows is searchable here.
        Entry(id: ID.about, section: .about, title: "About Apex Hi-Res Player",
              keywords: ["version", "build", "logo", "icon", "app works until", "songs", "albums", "tracks", "count",
                         "storage used", "space", "disk", "size",
                         "licence", "licences", "license", "licenses", "open source", "thanks", "credits",
                         "decoders", "formats", "codecs", "flac", "alac", "wav", "aiff", "mp3", "aac", "ape",
                         "wavpack", "opus", "vorbis", "dsf", "dff", "dts", "ffmpeg",
                         "engine", "sfbaudioengine", "avaudioengine", "coreaudio"]),
    ]

    /// Rows that live on a page or sheet of their own; Settings itself shows them only in search results.
    private static let tuckedAway: Set<String> = [ID.scanLoudness, ID.macMirror, ID.iPadStandby, ID.lockScreenWhileSending]

    /// Rows on the Settings screen itself. The "Advanced" row comes on top of these.
    static let firstPageIDs: Set<String> = Set(entries.filter { $0.section != .advanced }.map(\.id)).subtracting(tuckedAway)

    static let allIDs: Set<String> = Set(entries.map(\.id))

    private static let byID: [String: Entry] = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })

    /// Lowercased, diacritic-free words (letters and digits only).
    static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// True when the query has at least one searchable word.
    static func isActive(_ query: String) -> Bool { !words(query).isEmpty }

    /// Every query word must be a whole word or a prefix of a word in the
    /// row's title, keywords or section header.
    static func matches(_ entry: Entry, query: String) -> Bool {
        let queryWords = words(query)
        guard !queryWords.isEmpty else { return true }
        let haystack = Set(words(([entry.title, entry.section.title] + entry.keywords).joined(separator: " ")))
        return queryWords.allSatisfy { q in haystack.contains { $0.hasPrefix(q) } }
    }

    static func matches(id: String, query: String) -> Bool {
        guard let entry = byID[id] else { return false }
        return matches(entry, query: query)
    }

    /// Ids of rows that match `query`, limited to `available` (rows that exist right now
    /// on this platform/device). An empty query returns every available id.
    static func matchingIDs(query: String, among available: Set<String> = allIDs) -> Set<String> {
        Set(entries.lazy.filter { available.contains($0.id) && matches($0, query: query) }.map(\.id))
    }

    static func sectionHasMatch(_ section: Section, in ids: Set<String>) -> Bool {
        entries.contains { $0.section == section && ids.contains($0.id) }
    }

    /// Whether a search shows the Advanced section.
    static func advancedHasMatch(in ids: Set<String>) -> Bool {
        sectionHasMatch(.advanced, in: ids)
    }
}
