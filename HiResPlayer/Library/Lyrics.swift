import Foundation
import SFBAudioEngine

/// Lyrics for one song: synced (from a .lrc file, or LRC text in the tags) or plain text.
struct Lyrics: Equatable {
    struct Line: Identifiable, Equatable {
        /// Position in `lines`.
        let id: Int
        /// When the line starts, in seconds (synced lyrics only).
        let time: Double?
        let text: String
    }

    var lines: [Line]
    var isSynced: Bool
    /// Where they came from, shown under them: the .lrc file's name, or "Tags".
    var source: String

    /// The line being sung at `seconds`: the last line that has started. Nil before the first line.
    func activeLine(at seconds: Double) -> Int? {
        guard isSynced, !lines.isEmpty else { return nil }
        var low = 0
        var high = lines.count - 1
        var found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if (lines[mid].time ?? 0) <= seconds {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }
}

/// Reads LRC lyrics: "[mm:ss.xx]text". A line with several times ("[00:12.00][01:45.00]text") shows at each
/// of them, [offset:+250] moves every line 250 ms earlier, word times ("<00:12.50>") are dropped and tag lines
/// such as [ar:Artist] are skipped. Text without any times comes back as plain lyrics.
enum LRCParser {
    /// Standard LRC tags. Anything else in brackets, such as "[Chorus]", is part of the lyrics.
    private static let tagKeys: Set<String> = [
        "ar", "ti", "al", "au", "by", "offset", "length", "re", "ve", "tool", "#", "la", "id", "lr", "kana", "key",
    ]

    static func parse(_ text: String, source: String) -> Lyrics? {
        // Burmese lyrics typed in Zawgyi become Unicode here, whatever the source.
        let text = Myanmar.fixed(text)
        var timed: [(time: Double, text: String)] = []
        var plain: [String] = []
        var offset = 0.0

        for raw in text.components(separatedBy: .newlines) {
            var rest = Substring(raw.trimmingCharacters(in: .whitespaces))
            var times: [Double] = []
            var isTagLine = false
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let inner = rest[rest.index(after: rest.startIndex)..<close]
                if let t = time(inner) {
                    times.append(t)
                } else if let colon = inner.firstIndex(of: ":"),
                          tagKeys.contains(inner[..<colon].trimmingCharacters(in: .whitespaces).lowercased()) {
                    let key = inner[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = inner[inner.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if key == "offset", let ms = Double(value) { offset = ms / 1000 }
                    isTagLine = true
                } else {
                    break
                }
                rest = rest[rest.index(after: close)...]
            }
            let words = removingWordTimes(String(rest)).trimmingCharacters(in: .whitespaces)
            if !times.isEmpty {
                for t in times { timed.append((t, words)) }
            } else if !isTagLine {
                plain.append(words)
            }
        }

        if !timed.isEmpty {
            // Sorted by time; lines with the same time keep their order in the file.
            let ordered = timed.enumerated().sorted { a, b in
                a.element.time != b.element.time ? a.element.time < b.element.time : a.offset < b.offset
            }
            let lines = ordered.enumerated().map { index, item in
                Lyrics.Line(id: index, time: max(0, item.element.time - offset), text: item.element.text)
            }
            return Lyrics(lines: lines, isSynced: true, source: source)
        }

        while plain.first?.isEmpty == true { plain.removeFirst() }
        while plain.last?.isEmpty == true { plain.removeLast() }
        guard !plain.isEmpty else { return nil }
        let lines = plain.enumerated().map { Lyrics.Line(id: $0.offset, time: nil, text: $0.element) }
        return Lyrics(lines: lines, isSynced: false, source: source)
    }

    /// "mm:ss", "mm:ss.xx", "mm:ss.xxx", "mm:ss,xx" or "mm:ss:xx" (hundredths), in seconds. Nil for anything else.
    static func time(_ tag: Substring) -> Double? {
        let parts = tag.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
            .split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        func isDigits(_ s: Substring) -> Bool { !s.isEmpty && s.allSatisfy { $0.isASCII && $0.isNumber } }
        guard isDigits(parts[0]), let minutes = Double(parts[0]) else { return nil }
        let secondParts = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        guard secondParts.count <= 2, isDigits(secondParts[0]),
              secondParts.count == 1 || isDigits(secondParts[1]),
              let seconds = Double(parts[1]) else { return nil }
        var total = minutes * 60 + seconds
        if parts.count == 3 {
            guard secondParts.count == 1, isDigits(parts[2]), let fraction = Double(parts[2]) else { return nil }
            total += fraction / pow(10, Double(parts[2].count))
        }
        return total
    }

    /// Drops enhanced-LRC word times such as "<00:12.50>" and keeps every other "<".
    static func removingWordTimes(_ text: String) -> String {
        guard text.contains("<") else { return text }
        var out = ""
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "<") {
            out += rest[..<open]
            let afterOpen = rest.index(after: open)
            if let close = rest[afterOpen...].firstIndex(of: ">"), time(rest[afterOpen..<close]) != nil {
                rest = rest[rest.index(after: close)...]
            } else {
                out += "<"
                rest = rest[afterOpen...]
            }
        }
        out += rest
        return out
    }
}

/// Finds lyrics for a song: a .lrc file next to it with the same name, then a .txt file with the same name,
/// then lyrics in its tags.
/// Nothing is looked up online, so there are no wrong matches.
enum LyricsLoader {
    static func load(for track: Track) -> Lyrics? {
        for ext in ["lrc", "txt"] {
            if let url = lrcFile(forAudioPath: track.filePath, extension: ext),
               let data = try? Data(contentsOf: url), !data.isEmpty, data.count < 2_000_000,
               let text = TextFileDecoder.decode(data),
               let lyrics = LRCParser.parse(text, source: url.lastPathComponent),
               let fitted = fit(lyrics, to: track) {
                return fitted
            }
        }
        if let file = try? AudioFile(readingPropertiesAndMetadataFrom: track.url),
           let text = file.metadata.lyrics, !text.isEmpty,
           let lyrics = LRCParser.parse(text, source: "Tags") {
            return fit(lyrics, to: track)
        }
        return nil
    }

    /// "Song.lrc" (or "Song.txt") for "Song.flac", in the same folder, in any letter case.
    static func lrcFile(forAudioPath path: String, extension ext: String = "lrc") -> URL? {
        let folder = (path as NSString).deletingLastPathComponent
        let base = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let wanted = comparable(base + "." + ext)
        let dir: URL
        if folder.hasPrefix("ext:") {
            // A linked folder outside the app ("ext:<UUID>/..."). Not reachable now: no file.
            guard let linked = ExternalFolderStore.shared.resolveExtPath(folder) else { return nil }
            dir = linked
        } else {
            dir = folder.isEmpty
                ? LibraryStore.musicRoot
                : LibraryStore.musicRoot.appendingPathComponent(folder, isDirectory: true)
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path),
              let match = names.first(where: { comparable($0) == wanted }) else { return nil }
        return dir.appendingPathComponent(match)
    }

    /// Case-insensitive, with Unicode normalised (a Mac may write "ガ" as two characters).
    private static func comparable(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// A CUE track plays a slice of one album file, so synced lyrics for that whole file are cut to the slice
    /// and shifted to start at zero. Plain lyrics of a whole album file can't be cut, so a CUE track shows none.
    private static func fit(_ lyrics: Lyrics, to track: Track) -> Lyrics? {
        guard let start = track.cueStart else { return lyrics }
        guard lyrics.isSynced else { return nil }
        let end = track.cueEnd ?? .greatestFiniteMagnitude
        let slice = lyrics.lines.filter { line in
            let t = line.time ?? 0
            return t >= start - 0.5 && t < end
        }
        guard !slice.isEmpty else { return nil }
        let lines = slice.enumerated().map { index, line in
            Lyrics.Line(id: index, time: max(0, (line.time ?? 0) - start), text: line.text)
        }
        return Lyrics(lines: lines, isSynced: true, source: lyrics.source)
    }
}

/// Tidies lyrics copied from a web page, so each line is a line that is sung.
/// Only things that are never sung go: web leftovers (tags, entities, links, "Embed"), credit lines, section
/// names in English ("[Chorus]", "Verse 2:", "(x2)" alone on a line) and extra blank lines. Words in any
/// language stay as they are, so Burmese, Japanese or Thai text is never removed by guess, and the joiners
/// (ZWJ, ZWNJ) and Burmese signs are kept. LRC times such as [01:23.45] stay too.
enum LyricsCleaner {
    struct Result: Equatable {
        var text: String
        /// Lines removed or changed.
        var changed: Int
    }

    /// Section names. Bare on a line only the plain ones ("Chorus", "Verse 2:"); in brackets also the rest
    /// ("[Break]", "[Verse 2: Someone]"), never words that go on ("(Break my heart)" is sung).
    private static let bareWords = "chorus|pre-chorus|prechorus|post-chorus|verse|bridge|intro|outro|refrain|"
        + "interlude|instrumental|hook"
    private static let bracketWords = bareWords + "|solo|break|breakdown|coda|tag|drop|rap|spoken|repeat|"
        + "repeat chorus|chorus repeat|final chorus|ending|part"
    private static let openMark = #"[\[\(\{【]"#
    private static let closeMark = #"[\]\)\}】]"#
    private static let times = #"(?:\s*[x×]\s*\d+)?"#

    /// "[Chorus]", "[Verse 2: Someone]", "(Bridge)", "Chorus:", "Verse 2", "Intro x2", "(x2)", "x3", "×2".
    private static let sectionLine = try! NSRegularExpression(
        pattern: "^(?:" + openMark + #"\s*(?:"# + bracketWords + #")\s*\d*\s*(?::[^\]\)\}】]*)?"# + times + #"\s*"# + closeMark
            + "|(?:" + bareWords + #")\s*\d*\s*:?"# + times
            + "|" + openMark + #"?\s*(?:[x×]\s*\d+|\d+\s*[x×]|repeat)\s*"# + closeMark + "?" + ")" + times + #"\s*:?$"#,
        options: [.caseInsensitive])
    /// A line that is only a link.
    private static let linkLine = try! NSRegularExpression(
        pattern: #"^\s*(?:https?://|www\.)\S+\s*$"#, options: [.caseInsensitive])
    /// Credit and source lines that are not sung.
    private static let creditLine = try! NSRegularExpression(
        pattern: #"^\s*(?:lyrics\s+by|written\s+by|words\s+by|music\s+by|composed\s+by|source\s*:|lyrics\s*:|"#
            + #"lyricist\s*:|songwriters?\s*:|you\s+might\s+also\s+like).*$"#,
        options: [.caseInsensitive])
    /// Genius puts "Embed" (or "123Embed") alone on the last line, or at the end of it.
    private static let embedLine = try! NSRegularExpression(pattern: #"^\s*\d*\s*Embed\s*$"#)
    private static let embedSuffix = try! NSRegularExpression(pattern: #"(?<=[^\s\d])\d+Embed\s*$"#)
    /// HTML line breaks and paragraph ends become new lines; other tags go. "<00:12.50>" (a word time) is not a tag.
    private static let breakTag = try! NSRegularExpression(pattern: #"<\s*(?:br|/p|/div|/li)\s*/?\s*>"#, options: [.caseInsensitive])
    private static let anyTag = try! NSRegularExpression(pattern: #"</?[A-Za-z][^<>]*>"#)

    static func clean(_ text: String) -> Result {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return Result(text: text, changed: 0) }
        // One kind of line ending, no BOM, ordinary spaces for the non-breaking ones.
        var t = text.replacingOccurrences(of: "\r\n", with: "\n")
        for ending in ["\r", "\u{2028}", "\u{2029}", "\u{0085}"] { t = t.replacingOccurrences(of: ending, with: "\n") }
        let original = t.components(separatedBy: "\n")
        var out: [String] = []
        var changed = 0
        for raw in original {
            var line = raw.replacingOccurrences(of: "\u{FEFF}", with: "")
            for space in ["\u{00A0}", "\u{202F}", "\u{2007}"] { line = line.replacingOccurrences(of: space, with: " ") }
            // Web leftovers: <br> splits the line, other tags go, entities become their characters.
            line = replace(breakTag, in: line, with: "\n")
            line = replace(anyTag, in: line, with: "")
            line = decodingEntities(line)
            line = replace(embedSuffix, in: line, with: "")
            var pieces: [String] = []
            for piece in line.components(separatedBy: "\n") {
                let trimmed = piece.trimmingCharacters(in: .whitespaces)
                if matches(sectionLine, trimmed) || matches(linkLine, trimmed) || matches(creditLine, trimmed)
                    || matches(embedLine, trimmed) {
                    continue
                }
                pieces.append(trimmed)
            }
            if pieces != [raw] { changed += 1 }
            out.append(contentsOf: pieces)
        }
        // At most one blank line in a row, none at the start or end.
        var tidy: [String] = []
        for line in out {
            if line.isEmpty && (tidy.isEmpty || tidy.last?.isEmpty == true) { changed += 1; continue }
            tidy.append(line)
        }
        while tidy.last?.isEmpty == true { tidy.removeLast(); changed += 1 }
        // Counted once per original line at most.
        return Result(text: tidy.joined(separator: "\n"), changed: min(changed, original.count))
    }

    /// &amp; &lt; &gt; &quot; &#39; &apos; &nbsp; and numeric ones (&#4096; &#x1000;).
    static func decodingEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let named: [String: String] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
                                       "#39": "'", "ndash": "–", "mdash": "—", "hellip": "…", "rsquo": "’",
                                       "lsquo": "‘", "rdquo": "”", "ldquo": "“"]
        var out = ""
        var rest = Substring(text)
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            let after = rest.index(after: amp)
            if let semi = rest[after...].prefix(10).firstIndex(of: ";") {
                let name = String(rest[after..<semi])
                var value: String?
                if let v = named[name.lowercased()] {
                    value = v
                } else if name.hasPrefix("#x") || name.hasPrefix("#X"), let n = UInt32(name.dropFirst(2), radix: 16) {
                    value = Unicode.Scalar(n).map { String(Character($0)) }
                } else if name.hasPrefix("#"), let n = UInt32(name.dropFirst()) {
                    value = Unicode.Scalar(n).map { String(Character($0)) }
                }
                if let value {
                    out += value
                    rest = rest[rest.index(after: semi)...]
                    continue
                }
            }
            out += "&"
            rest = rest[after...]
        }
        out += rest
        return out
    }

    // MARK: Long lines

    /// Lines longer than this (letters seen, spaces not counted) are offered "Split Long Lines".
    static let longLine = 60
    /// Burmese, Thai and Japanese letters are about twice as wide as Latin ones, so their lines are long sooner.
    static let longWideLine = 32
    /// A Burmese or Thai line without a split mark may be split at a space, if both parts keep this many letters.
    static let shortestSpaceHalf = 8

    /// The letters a person sees: grapheme clusters (a Burmese syllable with its signs is one), spaces not counted.
    static func visibleLength<S: StringProtocol>(_ text: S) -> Int {
        text.reduce(0) { $0 + ($1.isWhitespace ? 0 : 1) }
    }

    /// The limit for this line: 32 when it has Burmese, Thai or Japanese letters, 60 otherwise.
    static func limit(for line: String) -> Int {
        line.unicodeScalars.contains { isBurmeseOrThai($0) || isJapanese($0) } ? longWideLine : longLine
    }

    /// True when a line without times is longer than its limit and has a place to split.
    static func hasLongLines(_ text: String, limit: Int? = nil) -> Bool {
        text.components(separatedBy: "\n").contains { splitLine($0, limit: limit).count > 1 }
    }

    /// Splits long lines at ၊ ။ 、 。 , ; or / only (a comma or semicolon only before a space). "/" always ends a line
    /// there (it only separated two lines, and goes); at the other marks pieces are joined again while they fit,
    /// and the marks stay at the end of their piece. A Burmese or Thai piece that is still too long and has no mark
    /// is split at the space nearest its middle, never inside a letter. Lines with times and shorter lines stay.
    /// `limit` replaces the limit for every line (tests).
    static func splitLongLines(_ text: String, limit: Int? = nil) -> String {
        text.components(separatedBy: "\n").flatMap { splitLine($0, limit: limit) }.joined(separator: "\n")
    }

    private static func splitLine(_ line: String, limit fixed: Int?) -> [String] {
        let limit = fixed ?? limit(for: line)
        guard visibleLength(line) > limit, !isTimed(line) else { return [line] }
        let spaces = line.unicodeScalars.contains(where: isBurmeseOrThai)
        var lines: [String] = []
        for chunk in line.components(separatedBy: "/") {
            var current = ""
            for piece in pieces(chunk) {
                if current.isEmpty {
                    current = piece
                } else if visibleLength(current) + visibleLength(piece) <= limit {
                    current += (needsSpace(after: current) ? " " : "") + piece
                } else {
                    lines.append(current)
                    current = piece
                }
            }
            if !current.isEmpty { lines.append(current) }
        }
        if spaces { lines = lines.flatMap { splitAtSpace($0, limit: limit) } }
        return lines.count > 1 ? lines : [line]  // nothing to split at: the line exactly as it was
    }

    /// A piece over the limit split at the space nearest its middle where both parts keep 8 letters, again while
    /// a part is still too long. Only a lone space is a place to split, so a letter's signs are never cut off.
    private static func splitAtSpace(_ piece: String, limit: Int) -> [String] {
        let total = visibleLength(piece)
        guard total > limit else { return [piece] }
        let chars = Array(piece)
        var seen = 0
        var best: (index: Int, distance: Int)?
        for (i, ch) in chars.enumerated() {
            if ch.unicodeScalars.count == 1, ch.isWhitespace {
                if seen >= shortestSpaceHalf, total - seen >= shortestSpaceHalf {
                    let distance = abs(total - 2 * seen)
                    if best == nil || distance < best!.distance { best = (i, distance) }
                }
            } else if !ch.isWhitespace {
                seen += 1
            }
        }
        guard let best else { return [piece] }
        let left = String(chars[..<best.index]).trimmingCharacters(in: .whitespaces)
        let right = String(chars[(best.index + 1)...]).trimmingCharacters(in: .whitespaces)
        return splitAtSpace(left, limit: limit) + splitAtSpace(right, limit: limit)
    }

    private static func isBurmeseOrThai(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1000...0x109F, 0xA9E0...0xA9FF, 0xAA60...0xAA7F,  // Burmese and its extensions
             0x0E00...0x0E7F:                                    // Thai
            return true
        default:
            return false
        }
    }

    private static func isJapanese(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x31F0...0x31FF,  // kana
             0x3400...0x4DBF, 0x4E00...0x9FFF,  // kanji
             0xFF66...0xFF9F:                   // half-width kana
            return true
        default:
            return false
        }
    }

    private static func isTimed(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("["), let close = t.firstIndex(of: "]") else { return false }
        return LRCParser.time(t[t.index(after: t.startIndex)..<close]) != nil
    }

    private static func needsSpace(after piece: String) -> Bool {
        guard let last = piece.last else { return false }
        return !"၊။、。".contains(last)
    }

    /// The line cut after each split mark, trimmed, empty pieces left out.
    private static func pieces(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        let chars = Array(line)
        for (i, ch) in chars.enumerated() {
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if ch == "/" {
                result.append(current)
                current = ""
            } else if "၊။、。".contains(ch) {
                current.append(ch)
                result.append(current)
                current = ""
            } else if (ch == "," || ch == ";"), next == nil || next!.isWhitespace {
                current.append(ch)
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        return result.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}

/// Timing in progress for one song, kept after every tap so nothing is lost: closing the window, a call,
/// or the app being closed. Stored as JSON next to the pasted lyrics (same name, ".draft.json").
struct LyricsSyncDraft: Codable, Equatable {
    struct Item: Codable, Equatable {
        /// Empty: an instrumental gap.
        var text: String
        var time: Double?
    }

    var items: [Item]

    /// Sung lines (not gaps) and how many of them have a time.
    var lineCount: Int { items.filter { !$0.text.isEmpty }.count }
    var timedCount: Int { items.filter { !$0.text.isEmpty && $0.time != nil }.count }
    var isComplete: Bool { !items.isEmpty && items.allSatisfy { $0.time != nil } }
    var hasProgress: Bool { items.contains { $0.time != nil } }

    /// What Save writes: synced lyrics when every line is timed, otherwise nothing (the draft stays and the song
    /// keeps its lyrics as they are, so no line is dropped).
    var lrc: String? {
        guard isComplete else { return nil }
        return LRCWriter.text(items.map { (time: $0.time ?? 0, text: $0.text) })
    }

    /// The draft for edited lyrics: lines that are unchanged keep their times (matched in order, so moved or
    /// repeated lines are not mixed up), new or changed lines wait to be timed. A gap stays after the line it
    /// followed. Times stay in order: one that would come before the line above it is dropped.
    static func reconcile(_ old: [Item], with lines: [String]) -> [Item] {
        let oldLines = old.enumerated().filter { !$0.element.text.isEmpty }
        let a = oldLines.map { $0.element.text.trimmingCharacters(in: .whitespaces) }
        let b = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        // Longest common subsequence of the sung lines.
        var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var matchOf: [Int: Int] = [:]  // new line index -> old item index
        var i = 0, j = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] {
                matchOf[j] = oldLines[i].offset
                i += 1; j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        var result: [Item] = []
        var last = -Double.greatestFiniteMagnitude
        for (index, line) in lines.enumerated() {
            var item = Item(text: line, time: nil)
            if let oldIndex = matchOf[index], let t = old[oldIndex].time, t >= last {
                item.time = t
                last = t
            }
            result.append(item)
            // The gap that came right after this line, if it still fits in time.
            if let oldIndex = matchOf[index], item.time != nil, oldIndex + 1 < old.count, old[oldIndex + 1].text.isEmpty,
               let gap = old[oldIndex + 1].time, gap >= last {
                result.append(Item(text: "", time: gap))
                last = gap
            }
        }
        return result.filter { !($0.text.isEmpty && $0.time == nil) }
    }

    // MARK: Files

    static func fileURL(cacheKey: String) -> URL {
        PastedLyrics.folder.appendingPathComponent(cacheKey + ".draft.json")
    }

    static func load(from url: URL) -> LyricsSyncDraft? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LyricsSyncDraft.self, from: data)
    }

    func save(to url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        SafeAtomicWriter.write(data, to: url, label: "lyrics timing draft")
    }

    static func load(for track: Track) -> LyricsSyncDraft? {
        load(from: fileURL(cacheKey: OnlineLyrics.cacheKey(for: track)))
    }

    func save(for track: Track) {
        save(to: Self.fileURL(cacheKey: OnlineLyrics.cacheKey(for: track)))
    }

    static func remove(for track: Track) {
        try? FileManager.default.removeItem(at: fileURL(cacheKey: OnlineLyrics.cacheKey(for: track)))
    }
}
