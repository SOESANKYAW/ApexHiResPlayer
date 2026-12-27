import Foundation

/// Turns a small text file (CUE sheet, lyrics, playlist) into a String. Tries UTF-8 (with or without BOM),
/// UTF-16 (with a BOM, or plain text without one), Shift-JIS and EUC-JP (common in Japanese rips),
/// then Windows-1252 and Latin-1, which always decode.
enum TextFileDecoder {
    /// Every reading of the file that decodes, most likely first. Callers that can check the text
    /// (a CUE sheet must contain TRACK lines) take the first one that makes sense.
    static func candidates(_ data: Data) -> [String] {
        let head = [UInt8](data.prefix(3))
        if head.count == 3 && head[0] == 0xEF && head[1] == 0xBB && head[2] == 0xBF,
           let text = String(data: data, encoding: .utf8) {
            return [stripBOM(text)]
        }
        if head.count >= 2 && ((head[0] == 0xFF && head[1] == 0xFE) || (head[0] == 0xFE && head[1] == 0xFF)),
           let text = String(data: data, encoding: .utf16) {
            return [stripBOM(text)]
        }

        var out: [String] = []
        if let text = String(data: data, encoding: .utf8) { out.append(text) }

        // UTF-16 without a BOM: mostly-ASCII text then has a zero byte in every other position.
        let sample = [UInt8](data.prefix(4096))
        var evenZeros = 0
        var oddZeros = 0
        for (i, byte) in sample.enumerated() where byte == 0 {
            if i % 2 == 0 { evenZeros += 1 } else { oddZeros += 1 }
        }
        if (evenZeros + oddZeros) * 4 > sample.count {
            let order: [String.Encoding] = oddZeros >= evenZeros
                ? [.utf16LittleEndian, .utf16BigEndian]
                : [.utf16BigEndian, .utf16LittleEndian]
            for encoding in order {
                if let text = String(data: data, encoding: encoding) { out.append(text) }
            }
        }

        // Shift-JIS first, unless its result looks like EUC-JP read as Shift-JIS (mostly half-width katakana).
        let sjis = String(data: data, encoding: .shiftJIS)
        let euc = String(data: data, encoding: .japaneseEUC)
        if let sjis, let euc, looksLikeMisreadEUC(sjis) {
            out.append(euc)
            out.append(sjis)
        } else {
            if let sjis { out.append(sjis) }
            if let euc { out.append(euc) }
        }

        for encoding: String.Encoding in [.windowsCP1252, .isoLatin1] {
            if let text = String(data: data, encoding: encoding) { out.append(text) }
        }
        return out.map(stripBOM)
    }

    /// The most likely reading of the file.
    static func decode(_ data: Data) -> String? {
        candidates(data).first
    }

    private static func stripBOM(_ text: String) -> String {
        // U+FEFF is a character of its own (it never joins the next one), so dropping the first character drops it.
        guard text.unicodeScalars.first == "\u{FEFF}" else { return text }
        return String(text.dropFirst())
    }

    /// Half-width katakana are rare in real Japanese text, but EUC-JP bytes read as Shift-JIS turn into them.
    private static func looksLikeMisreadEUC(_ text: String) -> Bool {
        var halfWidth = 0
        var other = 0
        for scalar in text.unicodeScalars where scalar.value > 0x7F {
            if (0xFF61...0xFF9F).contains(scalar.value) { halfWidth += 1 } else { other += 1 }
        }
        return halfWidth >= 4 && halfWidth > other
    }
}
