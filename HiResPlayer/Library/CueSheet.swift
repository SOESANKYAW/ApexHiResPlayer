import Foundation

/// Minimal CUE sheet reader for single-file album rips (album.flac + album.cue, also APE / WavPack / WAV / DSF).
struct CueSheet {
    struct Entry {
        var number: Int
        var title: String?
        var performer: String?
        /// Start of INDEX 01, in seconds from the beginning of `fileName`.
        var start: Double
        var fileName: String
    }

    var title: String?
    var performer: String?
    var date: String?
    var genre: String?
    var entries: [Entry] = []

    /// Reads UTF-8 (with or without BOM), UTF-16, Shift-JIS (common for Japanese rips), EUC-JP, then Latin-1
    /// (the same loader as lyrics and playlist files).
    static func load(url: URL) -> CueSheet? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty, data.count < 2_000_000 else { return nil }
        for text in TextFileDecoder.candidates(data) where text.uppercased().contains("TRACK") {
            let sheet = parse(text)
            if !sheet.entries.isEmpty { return sheet }
        }
        return nil
    }

    static func parse(_ text: String) -> CueSheet {
        var sheet = CueSheet()
        var currentFile: String?
        var current: Entry?

        func finish() {
            if let c = current, c.start >= 0 { sheet.entries.append(c) }
            current = nil
        }

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\u{FEFF}", with: "")
            guard !line.isEmpty else { continue }
            let upper = line.uppercased()
            if upper.hasPrefix("FILE ") {
                finish()
                currentFile = quotedValue(String(line.dropFirst(5))) ?? firstWord(String(line.dropFirst(5)))
            } else if upper.hasPrefix("TRACK ") {
                finish()
                let parts = line.split(separator: " ")
                let number = parts.count > 1 ? Int(parts[1]) ?? (sheet.entries.count + 1) : sheet.entries.count + 1
                if let file = currentFile {
                    current = Entry(number: number, title: nil, performer: nil, start: -1, fileName: file)
                }
            } else if upper.hasPrefix("TITLE ") {
                let v = quotedValue(String(line.dropFirst(6))) ?? String(line.dropFirst(6))
                if current != nil { current?.title = v } else { sheet.title = v }
            } else if upper.hasPrefix("PERFORMER ") {
                let v = quotedValue(String(line.dropFirst(10))) ?? String(line.dropFirst(10))
                if current != nil { current?.performer = v } else { sheet.performer = v }
            } else if upper.hasPrefix("REM DATE ") {
                sheet.date = String(line.dropFirst(9)).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            } else if upper.hasPrefix("REM GENRE ") {
                sheet.genre = String(line.dropFirst(10)).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            } else if upper.hasPrefix("INDEX 01 ") {
                if let t = parseTime(String(line.dropFirst(9))) { current?.start = t }
            }
        }
        finish()
        return sheet
    }

    /// "mm:ss:ff" with 75 frames per second.
    private static func parseTime(_ s: String) -> Double? {
        let p = s.trimmingCharacters(in: .whitespaces).split(separator: ":").compactMap { Double($0) }
        guard p.count == 3 else { return nil }
        return p[0] * 60 + p[1] + p[2] / 75
    }

    private static func quotedValue(_ s: String) -> String? {
        guard let a = s.firstIndex(of: "\""), let b = s[s.index(after: a)...].firstIndex(of: "\"") else { return nil }
        return String(s[s.index(after: a)..<b])
    }

    private static func firstWord(_ s: String) -> String {
        String(s.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "")
    }
}
