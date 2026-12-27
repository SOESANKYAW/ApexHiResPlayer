import AVFoundation
import XCTest
@testable import HiResPlayer

/// DTS-in-WAV playback through the bundled FFmpeg DTS decoder (Vendor/FFmpegDTS).
/// Fixtures come from scripts/make-dts-fixtures.py: 1 s of 5.1, one tone per channel.
final class DTSDecoderTests: XCTestCase {
    /// L, R, C, LFE, Ls, Rs tones in the fixtures (Hz).
    private let tones: [Double] = [300, 500, 700, 80, 1100, 1300]

    private func fixture(_ name: String) throws -> URL {
        let url = Bundle(for: Self.self).url(forResource: name, withExtension: "wav")
        return try XCTUnwrap(url, "Missing fixture \(name).wav")
    }

    /// Reads everything; returns per-channel samples.
    private func readAll(_ src: PCMSource) throws -> [[Float]] {
        let ch = Int(src.format.channelCount)
        var out = Array(repeating: [Float](), count: ch)
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: 4096))
        while true {
            try src.read(into: buf)
            let n = Int(buf.frameLength)
            if n == 0 { break }
            for c in 0..<ch { out[c].append(contentsOf: UnsafeBufferPointer(start: buf.floatChannelData![c], count: n)) }
        }
        return out
    }

    /// Strongest of `candidates` in `x` (single-bin DFT magnitude), after skipping the start.
    private func dominantTone(_ x: [Float], rate: Double, candidates: [Double]) -> Double {
        let s = x.dropFirst(4096).prefix(16_384)
        var best = (f: 0.0, m: -1.0)
        for f in candidates {
            var re = 0.0, im = 0.0
            for (i, v) in s.enumerated() {
                let p = 2 * Double.pi * f * Double(i) / rate
                re += Double(v) * cos(p); im += Double(v) * sin(p)
            }
            let m = re * re + im * im
            if m > best.m { best = (f, m) }
        }
        return best.f
    }

    func testDTSFixturesDecodeAllChannelsInWAVOrder() throws {
        for name in ["dts_51_14bit_le", "dts_51_16bit_le"] {
            let url = try fixture(name)
            XCTAssertTrue(CompressedWAVCheck.isDTS(url), "\(name) should be detected as DTS")
            let src = try DTSPCMSource(url: url)
            XCTAssertEqual(src.format.channelCount, 6, name)
            XCTAssertEqual(src.format.sampleRate, 44_100, name)
            XCTAssertEqual(src.decodedCodec, "DTS 5.1(side)", name)
            XCTAssertFalse(src.isDoP)
            let samples = try readAll(src)
            let frames = samples[0].count
            XCTAssertGreaterThan(frames, 40_000, name)
            XCTAssertLessThanOrEqual(abs(Int64(frames) - src.length), 2048, "\(name): length estimate vs decoded")
            for (c, x) in samples.enumerated() {
                XCTAssertFalse(x.contains { !$0.isFinite }, "\(name) ch\(c) has NaN/Inf")
                let peak = x.map(abs).max() ?? 0
                XCTAssertGreaterThan(peak, 0.1, "\(name) ch\(c) silent")
                XCTAssertLessThan(peak, 1.0, "\(name) ch\(c) clipping")
                if c != 3 {  // LFE is band-limited; checked separately
                    XCTAssertEqual(dominantTone(x, rate: 44_100, candidates: tones), tones[c], "\(name) ch\(c) holds the wrong tone")
                }
            }
            XCTAssertEqual(dominantTone(samples[3], rate: 44_100, candidates: tones), 80, "\(name) LFE")
        }
    }

    func testDTSSeekLandsOnTheRightFrame() throws {
        let src = try DTSPCMSource(url: try fixture("dts_51_14bit_le"))
        let all = try readAll(src)
        let target: AVAudioFramePosition = 22_050
        try XCTSkipUnless(all[0].count > Int(target) + 2048, "decode too short: \(all[0].count)")
        try src.seek(to: target)
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: 2048))
        try src.read(into: buf)
        XCTAssertEqual(buf.frameLength, 2048)
        // After a reset the decoder warms up for one frame, which the seek discards: samples match a straight decode.
        var maxErr: Float = 0
        for i in 0..<2048 { maxErr = max(maxErr, abs(buf.floatChannelData![0][i] - all[0][Int(target) + i])) }
        XCTAssertLessThan(maxErr, 1e-3, "seek is off")
    }

    func testDTSFolds51ToStereoWithoutClippingAndIsNeverBitPerfect() throws {
        let dts = try DTSPCMSource(url: try fixture("dts_51_14bit_le"))
        let stereo = try StereoDownmixSource(inner: dts)
        XCTAssertEqual(stereo.format.channelCount, 2)
        XCTAssertEqual(stereo.downmixedFromChannels, 6)
        XCTAssertEqual(stereo.decodedCodec, "DTS 5.1(side)")
        let samples = try readAll(stereo)
        XCTAssertLessThanOrEqual(samples.flatMap { $0 }.map(abs).max() ?? 2, 1.0)

        var status = OutputStatus()
        status.nativeRate = 44_100
        status.outputRate = 44_100
        status.isUSB = true
        status.outputKind = .usbDAC
        XCTAssertTrue(status.isBitPerfect)
        status.decodedCodec = "DTS-ES 6.1"
        XCTAssertFalse(status.isBitPerfect)
        XCTAssertEqual(status.detailLines.first { $0.0 == "Decoding" }?.1, "DTS-ES 6.1 → PCM 44.1 kHz (FFmpeg)")
    }

    func testPlainWAVKeepsThePCMPath() throws {
        // A normal 16-bit stereo WAV must not be mistaken for DTS.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("plain-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 2, interleaved: true))
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100))
        buf.frameLength = 44_100
        for i in 0..<44_100 {
            let v = Int16(8000 * sin(2 * Double.pi * 440 * Double(i) / 44_100))
            buf.int16ChannelData![0][2 * i] = v
            buf.int16ChannelData![0][2 * i + 1] = v
        }
        try file.write(from: buf)
        XCTAssertFalse(CompressedWAVCheck.isDTS(url))
        XCTAssertThrowsError(try DTSPCMSource(url: url), "plain PCM must not decode as DTS")
    }

    func testLibraryScanLabelsDTSWavAsDTSNotLossless() throws {
        let url = try fixture("dts_51_14bit_le")
        var cache: [String: String?] = [:]
        let t = try XCTUnwrap(LibraryScanner.readTrack(url: url, relativePath: "DTS/dts_51_14bit_le.wav", size: 1,
                                                     modified: Date(), folderArtCache: &cache))
        XCTAssertEqual(t.dtsCodec, "DTS 5.1(side)")
        XCTAssertTrue(t.isDTS)
        XCTAssertEqual(t.channels, 6)
        XCTAssertEqual(t.sampleRate, 44_100)
        XCTAssertNil(t.bitDepth)
        XCTAssertEqual(t.duration, 1.0, accuracy: 0.1)
        XCTAssertFalse(t.isLossless)
        XCTAssertFalse(t.isHiRes)
        XCTAssertEqual(t.qualityLabel, "DTS")
        XCTAssertEqual(t.formatDetail, "DTS 5.1(side) · 44.1 kHz · WAV")

        // A normal WAV is checked once and stays Lossless.
        var plain = Track(relativePath: "a.wav", fileSize: 1, modified: Date(), duration: 1, sampleRate: 44_100,
                          channels: 2, formatName: "WAV")
        plain.bitDepth = 16
        LibraryScanner.applyDTSProbe(to: &plain, url: URL(fileURLWithPath: "/nonexistent.wav"))
        XCTAssertEqual(plain.dtsCodec, "")
        XCTAssertFalse(plain.isDTS)
        XCTAssertTrue(plain.isLossless)
        XCTAssertEqual(plain.qualityLabel, "Lossless")
    }

    func testOldLibraryCacheWithoutDTSFieldStillDecodes() throws {
        var t = Track(relativePath: "x.wav", fileSize: 1, modified: Date(timeIntervalSince1970: 0), duration: 1,
                      sampleRate: 44_100, channels: 2, formatName: "WAV")
        t.dtsCodec = "DTS-ES 6.1"
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode([t])) as? [[String: Any]])
        json[0].removeValue(forKey: "dtsCodec")   // what a cache written before DTS support looks like
        let old = try JSONDecoder().decode([Track].self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old[0].dtsCodec, "unchecked: the next scan re-reads this WAV")
        XCTAssertTrue(old[0].isWAV)
        XCTAssertTrue(old[0].isLossless)
    }

    func testBundledFFmpegVersion() {
        XCTAssertTrue(DTSPCMSource.ffmpegVersion.hasPrefix("9.1"), DTSPCMSource.ffmpegVersion)
    }
}
