import Foundation

/// Burmese text in the old Zawgyi font encoding, turned into standard Unicode.
///
/// Many Myanmar lyrics, tags and web pages are still typed in Zawgyi, which reuses Unicode's Burmese code
/// points in a different order, so with a normal (Unicode) font it shows as broken letters. Text is only
/// converted when it looks like Zawgyi, so Unicode Burmese, Shan and every other language are left alone.
/// The conversion is the ICU "Zawgyi-my" transform built into the system (CLDR's rules, also used by Android).
enum Myanmar {
    private static let transform = StringTransform("Zawgyi-my")

    /// Unicode text: converted when it looks like Zawgyi, otherwise (or if the system can't convert) unchanged.
    static func fixed(_ text: String) -> String {
        guard isZawgyi(text) else { return text }
        return text.applyingTransform(transform, reverse: false) ?? text
    }

    static func fixed(_ text: String?) -> String? {
        text.map { fixed($0) }
    }

    /// True when the system has the converter (checked once with a known Zawgyi word).
    static let canConvert: Bool = {
        // "ေမာင္" in Zawgyi is "မောင်" (Maung) in Unicode.
        "\u{1031}\u{1019}\u{102C}\u{1004}\u{1039}".applyingTransform(transform, reverse: false)
            == "\u{1019}\u{1031}\u{102C}\u{1004}\u{103A}"
    }()

    /// Distinguishes Zawgyi Burmese from Unicode Burmese (and Shan/Mon/Karen Unicode).
    /// Checks both Zawgyi-only glyph slots/orders and Unicode-only markers (kinzi, U+103C, U+103E, final asat),
    /// so stacked Unicode Pali words ("မန္တလေး", "အင်္ဂလိပ်") stay untouched while common Zawgyi words ("မြန်မာ") convert.
    static func isZawgyi(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars.map(\.value))
        var burmese = 0
        for v in scalars where isMyanmar(v) { burmese += 1 }
        guard burmese > 0 else { return false }

        var zgScore = 0
        var uniScore = 0

        for (i, v) in scalars.enumerated() {
            let prev: UInt32 = i > 0 ? scalars[i - 1] : 0
            let next: UInt32 = i + 1 < scalars.count ? scalars[i + 1] : 0
            let next2: UInt32 = i + 2 < scalars.count ? scalars[i + 2] : 0

            // Definite Unicode kinzi: င + ် + ္ + consonant (1004 103A 1039 C)
            if v == 0x1039 && i >= 2 && scalars[i - 2] == 0x1004 && prev == 0x103A && isConsonant(next) {
                uniScore += 3
                continue
            }

            // Definite Unicode-only medials: 103C (ြ), 103E (ှ)
            if v == 0x103C || v == 0x103E {
                uniScore += 3
                continue
            }

            // Zawgyi-only Burmese glyph slots
            if (0x1060...0x1084).contains(v) || v == 0x108A || v == 0x108F || v == 0x1094 || v == 0x1095
                || v == 0x1033 || v == 0x1034 {
                zgScore += 3
                continue
            }

            if v == 0x1031 || v == 0x103B {
                if i == 0 || !isMyanmar(prev) { zgScore += 3 }
                if v == 0x1031 && (next == 0x103B || (0x107E...0x1084).contains(next)) { zgScore += 3 }
            } else if v == 0x1039 {
                if i + 1 >= scalars.count || !isConsonant(next) || (i > 0 && !isConsonant(prev)) {
                    zgScore += 3
                } else if prev == 0x101A || prev == 0x100A || (prev == 0x1005 && next != 0x1005 && next != 0x1006) {
                    zgScore += 2
                }
            } else if v == 0x103A {
                if (0x102D...0x1030).contains(next) || next == 0x1032 || next == 0x1036
                    || (next == 0x1039 && !(prev == 0x1004 && isConsonant(next2))) {
                    zgScore += 3
                } else if prev == 0x1001 || prev == 0x1016 {
                    zgScore += 2
                } else {
                    uniScore += 1
                }
            }
        }
        guard zgScore > 0 else { return false }
        return zgScore > uniScore
    }

    private static func isMyanmar(_ v: UInt32) -> Bool {
        (0x1000...0x109F).contains(v) || (0xA9E0...0xA9FF).contains(v) || (0xAA60...0xAA7F).contains(v)
    }

    private static func isConsonant(_ v: UInt32) -> Bool {
        (0x1000...0x1021).contains(v)
    }
}

/// Lyrics the person pasted for one song (copied from a web page, YouTube, a chord site and so on).
/// Kept in the app (Application Support/Pasted Lyrics), so they work offline and win over every other source.
/// Plain text or LRC with [mm:ss.xx] times both work. Zawgyi is turned into Unicode when saved.
enum PastedLyrics {
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pasted Lyrics", isDirectory: true)
    }

    static func text(for track: Track) -> String? {
        guard let data = try? Data(contentsOf: url(track)), let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    static func save(_ text: String, for track: Track) {
        let clean = Myanmar.fixed(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { remove(for: track); return }
        SafeAtomicWriter.write(Data(clean.utf8), to: url(track), label: "pasted lyrics")
    }

    static func remove(for track: Track) {
        try? FileManager.default.removeItem(at: url(track))
    }

    private static func url(_ track: Track) -> URL {
        // Same naming as the online lyrics cache: a hash of the song's path in the library.
        folder.appendingPathComponent(OnlineLyrics.cacheKey(for: track) + ".lrc")
    }
}

extension LyricsLoader {
    /// Pasted lyrics for this song. Like online lyrics they belong to the song itself, so a CUE track's
    /// lyrics are used as they are.
    static func loadPasted(for track: Track) -> Lyrics? {
        guard let text = PastedLyrics.text(for: track) else { return nil }
        return LRCParser.parse(text, source: "Pasted")
    }
}
