import Foundation

/// The 10-band graphic EQ, or a parametric headphone profile.
enum EQMode: String, CaseIterable, Identifiable, Codable {
    case graphic, profile
    var id: String { rawValue }
    var label: String {
        switch self {
        case .graphic: return "10-band"
        case .profile: return "Headphone Profile"
        }
    }
}

/// How a filter's Q becomes the bandwidth in octaves that Apple's EQ unit takes.
/// `standard` is the usual relation, octaves = (2 / ln 2) × asinh(1 / (2Q)). `warped` also multiplies by
/// sin(w0) / w0, the correction the Audio EQ Cookbook uses for digital filters. The EQ accuracy check
/// measures which one Apple's unit follows.
enum BandwidthMapping: String, CaseIterable, Codable {
    case standard, warped
    var label: String { rawValue }
}

/// One EQ filter, in the terms AutoEq and oratory1990 use.
struct EQFilter: Codable, Hashable {
    enum Kind: String, Codable {
        case peak = "PK", lowShelf = "LSC", highShelf = "HSC"
    }

    var kind: Kind
    /// Centre (peak) or midpoint (shelf) frequency, Hz.
    var frequency: Float
    /// dB.
    var gain: Float
    var q: Float

    /// Q of a band one octave wide, used for the 10-band EQ.
    static let graphicQ: Float = 1.414_213_6

    /// The 10-band graphic EQ as filters.
    static func graphic(gains: [Float]) -> [EQFilter] {
        zip(EQPreset.frequencies, gains).map { EQFilter(kind: .peak, frequency: $0, gain: $1, q: graphicQ) }
    }

    var summary: String {
        let f = frequency >= 1000 ? String(format: "%.2f kHz", frequency / 1000) : String(format: "%.0f Hz", frequency)
        return "\(kind.rawValue) \(f), \(String(format: "%+.1f dB", gain)), Q \(String(format: "%.2f", q))"
    }
}

/// A parametric EQ for one pair of headphones, imported from an AutoEq or oratory1990 text file.
struct EQProfile: Codable, Identifiable, Hashable {
    /// An output this profile is set for (Bluetooth headphones, a USB DAC or a transmitter).
    struct Output: Codable, Hashable {
        var uid: String
        var name: String
    }

    var id = UUID()
    var name: String
    /// The file's own pre-amp, dB (0 or negative).
    var preamp: Float
    var filters: [EQFilter]
    var outputs: [Output] = []

    func isTied(to uid: String) -> Bool {
        !uid.isEmpty && outputs.contains { $0.uid == uid }
    }

    /// Pre-amp actually used: the file's own, or lower if the filters boost by more than that,
    /// so the EQ never clips.
    var safePreampDB: Float {
        min(preamp, EQMath.safePreampDB(filters))
    }
}

/// The filter maths, as AutoEq designs its filters (RBJ Audio EQ Cookbook biquads).
enum EQMath {
    /// 1/24-octave steps from 20 Hz to 20 kHz, for curves and checks.
    static let checkFrequencies: [Double] = (0...240).map { 20 * pow(2, Double($0) / 24) }.filter { $0 <= 20_000.5 }

    /// Bandwidth in octaves for Apple's EQ unit from a filter's Q, kept inside Apple's 0.05 to 5 octaves.
    /// Q 0.70 → 1.92, Q 1.41 → 1.00, Q 4.0 → 0.36 octaves (standard mapping).
    static func octaves(fromQ q: Float, frequency: Float, sampleRate: Double, mapping: BandwidthMapping) -> Float {
        var octaves = (2 / log(2.0)) * asinh(1 / (2 * Double(max(q, 0.01))))
        if mapping == .warped, sampleRate > 0 {
            let w0 = 2 * Double.pi * Double(frequency) / sampleRate
            if w0 > 0 && w0 < Double.pi { octaves *= sin(w0) / w0 }
        }
        return Float(min(5, max(0.05, octaves)))
    }

    /// Q of a band `octaves` wide (the inverse of the standard mapping).
    static func q(fromOctaves octaves: Double) -> Double {
        let p = pow(2, octaves)
        return sqrt(p) / (p - 1)
    }

    /// Response of one filter at `f` Hz, in dB.
    static func responseDB(_ filter: EQFilter, at f: Double, sampleRate fs: Double) -> Double {
        let a = pow(10, Double(filter.gain) / 40)
        let w0 = 2 * Double.pi * Double(filter.frequency) / fs
        let cw = cos(w0)
        let alpha = sin(w0) / (2 * Double(max(filter.q, 0.01)))
        let b0, b1, b2, a0, a1, a2: Double
        switch filter.kind {
        case .peak:
            b0 = 1 + alpha * a
            b1 = -2 * cw
            b2 = 1 - alpha * a
            a0 = 1 + alpha / a
            a1 = -2 * cw
            a2 = 1 - alpha / a
        case .lowShelf:
            let s = 2 * sqrt(a) * alpha
            b0 = a * ((a + 1) - (a - 1) * cw + s)
            b1 = 2 * a * ((a - 1) - (a + 1) * cw)
            b2 = a * ((a + 1) - (a - 1) * cw - s)
            a0 = (a + 1) + (a - 1) * cw + s
            a1 = -2 * ((a - 1) + (a + 1) * cw)
            a2 = (a + 1) + (a - 1) * cw - s
        case .highShelf:
            let s = 2 * sqrt(a) * alpha
            b0 = a * ((a + 1) + (a - 1) * cw + s)
            b1 = -2 * a * ((a - 1) + (a + 1) * cw)
            b2 = a * ((a + 1) + (a - 1) * cw - s)
            a0 = (a + 1) - (a - 1) * cw + s
            a1 = 2 * ((a - 1) - (a + 1) * cw)
            a2 = (a + 1) - (a - 1) * cw - s
        }
        let w = 2 * Double.pi * f / fs
        let c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w)
        let nr = b0 + b1 * c1 + b2 * c2
        let ni = -(b1 * s1 + b2 * s2)
        let dr = a0 + a1 * c1 + a2 * c2
        let di = -(a1 * s1 + a2 * s2)
        return 10 * log10((nr * nr + ni * ni) / (dr * dr + di * di))
    }

    /// The curve near the top of the range changes with the sample rate (a 16 kHz band is wider at 192 kHz than at
    /// 48 kHz), so the pre-amp has to suit all of them.
    private static let checkRates: [Double] = [44_100, 96_000, 384_000]

    /// Pre-amp (0 or negative) that keeps the combined curve at or below 0 dB at any sample rate. Neighbouring bands
    /// overlap and add up, so this can be lower than the highest single band. Exactly 0 when nothing is boosted.
    static func safePreampDB(_ filters: [EQFilter]) -> Float {
        guard filters.contains(where: { $0.gain > 0 }) else { return 0 }
        let top = checkRates.map { maxBoostDB(filters, sampleRate: $0) }.max() ?? 0
        return top > 0 ? -top : 0
    }

    /// Highest point of the combined curve, in dB.
    static func maxBoostDB(_ filters: [EQFilter], sampleRate: Double = 48_000) -> Float {
        guard !filters.isEmpty else { return 0 }
        var top = -Double.infinity
        for f in checkFrequencies {
            let total = filters.reduce(0.0) { $0 + responseDB($1, at: f, sampleRate: sampleRate) }
            top = max(top, total)
        }
        return Float(top)
    }
}

/// Reads AutoEq, oratory1990 and Equalizer APO parametric EQ text, for example
///     Preamp: -6.2 dB
///     Filter 1: ON PK Fc 105 Hz Gain -4.2 dB Q 0.70
/// It takes the Preamp line and PK, LSC and HSC filters (LS / HS without a Q get Q 0.71, "BW Oct" is converted),
/// and skips everything else.
enum AutoEqParser {
    struct Result {
        var preamp: Float?
        var filters: [EQFilter]
        /// Filter lines that were off, unreadable, or of a kind this EQ doesn't do (low-pass, notch…).
        var skipped: Int
        /// Filters over the EQ's 16 bands, left out.
        var dropped: Int
    }

    enum ParseError: LocalizedError {
        case noFilters, tooLarge
        var errorDescription: String? {
            switch self {
            case .noFilters:
                return "No PK, LSC or HSC filter lines found. Use AutoEq's ParametricEQ.txt (not GraphicEQ or FixedBandEQ)."
            case .tooLarge:
                return "That file is too large to be an EQ profile."
            }
        }
    }

    static let maxFilters = 16

    private static let kinds: [String: EQFilter.Kind] = [
        "PK": .peak, "PEQ": .peak, "PEAK": .peak,
        "LS": .lowShelf, "LSC": .lowShelf, "LSQ": .lowShelf,
        "HS": .highShelf, "HSC": .highShelf, "HSQ": .highShelf,
    ]

    static func parse(_ text: String) throws -> Result {
        var result = Result(preamp: nil, filters: [], skipped: 0, dropped: 0)
        let lines = text.replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        for line in lines {
            let tokens = line.split(whereSeparator: { $0.isWhitespace }).map { String($0) }
            guard let first = tokens.first?.lowercased(), !first.hasPrefix("#") else { continue }
            // Lowercased, with a trailing colon dropped, so "Fc:" and "Gain:" read like "Fc" and "Gain".
            let low = tokens.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ":")) }
            if first.hasPrefix("preamp") {
                if let v = tokens.dropFirst().lazy.compactMap({ number($0) }).first { result.preamp = Float(v) }
                continue
            }
            guard first.hasPrefix("filter") else { continue }
            // "Filter 1: ON PK …" or "Filter: ON PK …". OFF filters are skipped.
            guard let on = low.prefix(3).firstIndex(of: "on") else {
                result.skipped += 1
                continue
            }
            guard let kind = tokens.dropFirst(on + 1).prefix(2).lazy.compactMap({ kinds[$0.uppercased()] }).first,
                  let fc = value(after: "fc", in: low, tokens: tokens), fc >= 1, fc <= 100_000 else {
                result.skipped += 1
                continue
            }
            let gain = value(after: "gain", in: low, tokens: tokens) ?? 0
            var q = value(after: "q", in: low, tokens: tokens)
            if q == nil, let i = low.firstIndex(of: "bw"), i + 2 < tokens.count, low[i + 1] == "oct",
               let octaves = number(tokens[i + 2]), octaves > 0 {
                q = EQMath.q(fromOctaves: octaves)
            }
            let qValue: Double
            if let q, q > 0 {
                qValue = q
            } else if kind != .peak {
                qValue = 0.707_1  // Equalizer APO "LS" / "HS" written without a Q
            } else {
                result.skipped += 1
                continue
            }
            result.filters.append(EQFilter(kind: kind, frequency: Float(fc),
                                           gain: Float(max(-24, min(24, gain))), q: Float(qValue)))
        }
        if result.filters.count > maxFilters {
            result.dropped = result.filters.count - maxFilters
            result.filters = Array(result.filters.prefix(maxFilters))
        }
        guard !result.filters.isEmpty else { throw ParseError.noFilters }
        return result
    }

    /// Makes a profile from profile text. A missing Preamp line is fine: the app works out a safe one.
    static func makeProfile(name: String, text: String) throws -> (profile: EQProfile, result: Result) {
        let result = try parse(text)
        let profile = EQProfile(name: name, preamp: min(0, result.preamp ?? 0), filters: result.filters)
        return (profile, result)
    }

    /// Reads a profile file written in UTF-8, UTF-16, Shift-JIS, EUC-JP, Windows-1252 or Latin-1.
    static func loadText(url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        guard data.count < 1_000_000 else { throw ParseError.tooLarge }
        let encodings: [String.Encoding] = [.utf8, .utf16, .shiftJIS, .japaneseEUC, .windowsCP1252, .isoLatin1]
        for encoding in encodings {
            if let text = String(data: data, encoding: encoding), text.lowercased().contains("filter") { return text }
        }
        throw ParseError.noFilters
    }

    /// "Sony WH-1000XM5 ParametricEQ.txt" → "Sony WH-1000XM5"
    static func profileName(fromFileName fileName: String) -> String {
        var name = (fileName as NSString).deletingPathExtension
        for suffix in [" ParametricEQ", "_ParametricEQ", "-ParametricEQ", " Parametric EQ"]
        where name.lowercased().hasSuffix(suffix.lowercased()) {
            name = String(name.dropLast(suffix.count))
        }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "Imported profile" : trimmed
    }

    private static func value(after key: String, in low: [String], tokens: [String]) -> Double? {
        guard let i = low.firstIndex(of: key), i + 1 < tokens.count, let v = number(tokens[i + 1]) else { return nil }
        // "Fc 1.2 kHz"
        if i + 2 < low.count && low[i + 2] == "khz" { return v * 1000 }
        return v
    }

    /// "-4.2", "105Hz", "-4.2dB", "1.2kHz", or "−4,2" as some web pages and locales write it.
    private static func number(_ token: String) -> Double? {
        var t = token.lowercased()
            .replacingOccurrences(of: "\u{2212}", with: "-")
            .replacingOccurrences(of: "\u{2013}", with: "-")
        var scale = 1.0
        if t.hasSuffix("khz") {
            t.removeLast(3)
            scale = 1000
        } else if t.hasSuffix("hz") || t.hasSuffix("db") {
            t.removeLast(2)
        }
        if t.contains(",") && !t.contains(".") { t = t.replacingOccurrences(of: ",", with: ".") }
        return Double(t).map { $0 * scale }
    }
}

/// Saves and loads the imported profiles (Application Support/eq-profiles.json).
enum EQProfileStore {
    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("eq-profiles.json")
    }

    static func load() -> [EQProfile] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([EQProfile].self, from: data)) ?? []
    }

    static func save(_ profiles: [EQProfile]) {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        SafeAtomicWriter.write(data, to: url, label: "EQ profiles", allowEmpty: true)
    }
}
