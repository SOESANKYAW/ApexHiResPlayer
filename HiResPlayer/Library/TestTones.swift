import Foundation

/// Writes short test-tone WAV files into Documents/Test Tones, to check that the DAC really
/// switches rate (the Now Playing info shows the rate the hardware runs at).
enum TestTones {
    struct Spec {
        let rate: Int
        let bits: Int
        var fileName: String { "Test \(bits)-bit \(Track.rateString(Double(rate)).replacingOccurrences(of: " ", with: "")) 1kHz -12dB.wav" }
    }

    static let specs: [Spec] = [
        Spec(rate: 44_100, bits: 16), Spec(rate: 48_000, bits: 24), Spec(rate: 96_000, bits: 24),
        Spec(rate: 192_000, bits: 24), Spec(rate: 384_000, bits: 24),
    ]

    static var folder: URL { LibraryStore.musicRoot.appendingPathComponent("Test Tones", isDirectory: true) }

    /// 1 kHz sine at -12 dBFS, 20 s, stereo, with 10 ms fades. Returns the number of files written.
    @discardableResult
    static func generate(seconds: Double = 20) throws -> Int {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var count = 0
        for spec in specs {
            let url = folder.appendingPathComponent(spec.fileName)
            if FileManager.default.fileExists(atPath: url.path) { continue }
            try wav(spec: spec, seconds: seconds).write(to: url, options: .atomic)
            count += 1
        }
        return count
    }

    private static func wav(spec: Spec, seconds: Double) -> Data {
        let channels = 2
        let bytesPerSample = spec.bits / 8
        let frames = Int(Double(spec.rate) * seconds)
        let dataSize = frames * channels * bytesPerSample
        var d = Data(capacity: 44 + dataSize)
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataSize); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(channels); u32(spec.rate)
        u32(spec.rate * channels * bytesPerSample); u16(channels * bytesPerSample); u16(spec.bits)
        d.append(contentsOf: Array("data".utf8)); u32(dataSize)

        let amplitude = pow(10.0, -12.0 / 20.0)
        let maxValue = Double((1 << (spec.bits - 1)) - 1)
        let fade = Double(spec.rate) * 0.01
        let w = 2 * Double.pi * 1000 / Double(spec.rate)
        var bytes = [UInt8](repeating: 0, count: dataSize)
        var o = 0
        for i in 0..<frames {
            let env = min(1, Double(i) / fade, Double(frames - 1 - i) / fade)
            let v = Int32((sin(w * Double(i)) * amplitude * env * maxValue).rounded())
            for _ in 0..<channels {
                for b in 0..<bytesPerSample {
                    bytes[o] = UInt8(truncatingIfNeeded: v >> (8 * b)); o += 1
                }
            }
        }
        d.append(contentsOf: bytes)
        return d
    }
}
