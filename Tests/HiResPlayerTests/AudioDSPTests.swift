import Accelerate
import AVFoundation
import XCTest
@testable import HiResPlayer

final class AudioDSPTests: XCTestCase {
    func testEQBandwidthDefaultAndOfflineFFTOracle() throws {
        _ = AppSettings.shared
        let registered = UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)
        XCTAssertEqual(registered["eqBandwidthMapping"] as? String, BandwidthMapping.warped.rawValue)

        let profiles = [
            """
            Preamp: -6.0 dB
            Filter 1: ON PK Fc 100 Hz Gain 3.0 dB Q 1.00
            Filter 2: ON PK Fc 1000 Hz Gain -3.0 dB Q 2.00
            Filter 3: ON PK Fc 10000 Hz Gain 6.0 dB Q 4.00
            """,
            """
            Preamp: -6.2 dB
            Filter 1: ON LSC Fc 105 Hz Gain -5.5 dB Q 0.70
            Filter 2: ON PK Fc 185 Hz Gain -3.2 dB Q 0.65
            Filter 3: ON PK Fc 520 Hz Gain 1.8 dB Q 1.50
            Filter 4: ON PK Fc 1450 Hz Gain -2.0 dB Q 2.20
            Filter 5: ON PK Fc 2650 Hz Gain 4.5 dB Q 2.00
            Filter 6: ON PK Fc 3900 Hz Gain 2.2 dB Q 3.50
            Filter 7: ON PK Fc 5800 Hz Gain -3.5 dB Q 4.00
            Filter 8: ON PK Fc 7600 Hz Gain 3.0 dB Q 5.00
            Filter 9: ON HSC Fc 10000 Hz Gain 2.0 dB Q 0.70
            Filter 10: ON PK Fc 13500 Hz Gain -4.0 dB Q 3.00
            """,
        ]
        for text in profiles {
            let (profile, _) = try AutoEqParser.makeProfile(name: "Test", text: text)
            let report = try EQSelfCheck.run(filters: profile.filters, current: .warped)
            let stdErr = try XCTUnwrap(report.peakErrorDB[.standard])
            let warpErr = try XCTUnwrap(report.peakErrorDB[.warped])
            XCTAssertEqual(report.bestMapping, .warped)
            XCTAssertLessThan(warpErr, 0.05)
            XCTAssertGreaterThan(stdErr, 0.5)
        }
    }

    func testISO226IdentityBypassAndOfflineAVAudioUnitEQ() throws {
        let band1k = try XCTUnwrap(ISO226Loudness.bands.first { $0.frequency == 1000.0 })
        for phon in [20.0, 40.0, 60.0, 80.0, 90.0] {
            XCTAssertEqual(ISO226Loudness.splDB(band: band1k, phon: phon), phon, accuracy: 1e-9)
        }

        XCTAssertEqual(ISO226Loudness.contour(forOutputVolume: 0.85), .off)
        XCTAssertEqual(ISO226Loudness.contour(forOutputVolume: 1.00), .off)
        let mid = ISO226Loudness.contour(forOutputVolume: 0.52)
        XCTAssertTrue(mid.isActive)
        XCTAssertLessThan(mid.preampDB, 0)

        XCTAssertFalse(OutputKind.usbDAC.supportsAdaptiveLoudness)
        XCTAssertFalse(OutputKind.bluetoothTransmitter.supportsAdaptiveLoudness)
        XCTAssertTrue(OutputKind.bluetooth.supportsAdaptiveLoudness)
        XCTAssertTrue(OutputKind.earPodsUSBC.supportsAdaptiveLoudness)

        for targetPhon in [70.0, 60.0] {
            let contour = ISO226Loudness.contour(forPhon: targetPhon)
            let rendered = try renderOfflineContour(contour)
            let evalBands = ISO226Loudness.bands.filter { $0.frequency >= 25.0 }
            var maxShapeErr = 0.0
            var anchor1k = 0.0
            var peakAfterPreamp = -Double.infinity
            for (band, row) in zip(evalBands, rendered) {
                let target = ISO226Loudness.compensationDB(band: band, phon: targetPhon)
                maxShapeErr = max(maxShapeErr, abs(row.shapeDB - target))
                peakAfterPreamp = max(peakAfterPreamp, row.totalDB)
                if band.frequency == 1000.0 { anchor1k = row.shapeDB }
            }
            XCTAssertLessThan(maxShapeErr, 0.75)
            XCTAssertLessThan(abs(anchor1k), 0.25)
            XCTAssertLessThanOrEqual(peakAfterPreamp, 0.05)
        }
    }

    func testLoudnessMeterFloat64PrecisionAndSelfTest() throws {
        let selfTestResults = LoudnessAnalyzer.selfTest()
        XCTAssertEqual(selfTestResults.count, 6)
        for item in selfTestResults {
            XCTAssertTrue(item.passed, "Self-test failed: \(item.name) -> \(item.measured)")
        }

        for fs in [44_100.0, 48_000.0, 96_000.0, 192_000.0, 352_800.0, 384_000.0] {
            let meter = try XCTUnwrap(LoudnessMeter(sampleRate: fs, channels: 2))
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: fs, channels: 2))
            let amp = Float(pow(10.0, -23.0 / 20.0))
            var left = Int((4.0 * fs).rounded())
            var t = 0
            while left > 0 {
                let n = min(left, 32_768)
                let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)))
                let data = try XCTUnwrap(buf.floatChannelData)
                for i in 0..<n {
                    let v = amp * Float(sin(2.0 * Double.pi * 60.0 * Double(t + i) / fs))
                    data[0][i] = v
                    data[1][i] = v
                }
                buf.frameLength = AVAudioFrameCount(n)
                meter.process(buf)
                t += n
                left -= n
            }
            let lufs = try XCTUnwrap(meter.integrated)
            XCTAssertEqual(lufs, -26.63, accuracy: 0.05, "60 Hz drift at \(fs) Hz")
        }
    }

    func testDSD50kHzScarletBookLPFAndChunkInvariance() throws {
        XCTAssertLessThan(abs(biquadSineGainDB(fs: 176_400, freq: 1_000)), 0.01)
        XCTAssertLessThan(abs(biquadSineGainDB(fs: 176_400, freq: 20_000)), 0.01)
        XCTAssertEqual(biquadSineGainDB(fs: 176_400, freq: 50_000), -3.01, accuracy: 0.15)
        XCTAssertLessThan(biquadSineGainDB(fs: 176_400, freq: 70_000), -40.0)

        XCTAssertLessThan(abs(biquadSineGainDB(fs: 352_800, freq: 20_000)), 0.01)
        XCTAssertEqual(biquadSineGainDB(fs: 352_800, freq: 50_000), -3.01, accuracy: 0.15)
        XCTAssertLessThan(biquadSineGainDB(fs: 352_800, freq: 100_000), -45.0)

        let skipped88 = DSDToPCMConverter(channels: 2, halfbandStages: 2, gain: 1.995_262, outputRate: 88_200, ultrasonicFilter: true)
        XCTAssertFalse(skipped88.ultrasonicActive)

        var rng: UInt64 = 0x1234_5678_9ABC_DEF0
        let chunkSizes = [1, 17, 128, 1023, 8192]
        let totalPackets = chunkSizes.reduce(0, +)
        var dsdStream = [UInt8](repeating: 0, count: totalPackets * 2)
        for i in 0..<dsdStream.count {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            dsdStream[i] = UInt8(truncatingIfNeeded: rng >> 56)
        }
        for stages in [0, 1, 2] {
            for lsb in [false, true] {
                let chunked = DSDToPCMConverter(channels: 2, halfbandStages: stages, gain: 1.995_262)
                let single = DSDToPCMConverter(channels: 2, halfbandStages: stages, gain: 1.995_262)
                var outChunked = [[Float]](repeating: [], count: 2)
                var outSingle = [[Float]](repeating: [], count: 2)
                var offset = 0
                dsdStream.withUnsafeBufferPointer { buf in
                    let base = buf.baseAddress!
                    for sz in chunkSizes {
                        chunked.process(interleaved: base + offset * 2, packets: sz, lsbFirst: lsb, into: &outChunked)
                        offset += sz
                    }
                    single.process(interleaved: base, packets: totalPackets, lsbFirst: lsb, into: &outSingle)
                }
                let tol: Float = stages == 0 ? 0 : 1e-6 // Stage 1 lookup FIR is bit-exact; vDSP_desamp SIMD FMA differs by ~1 ULP across chunk sizes.
                for c in 0..<2 {
                    XCTAssertEqual(outChunked[c].count, outSingle[c].count)
                    for k in 0..<outChunked[c].count {
                        XCTAssertEqual(outChunked[c][k], outSingle[c][k], accuracy: tol)
                    }
                }
            }
        }

        let dsdRaw = synthDSD64(packets: 40_000, freq: 1_000, amp: 0.5)
        let noLPF = DSDToPCMConverter(channels: 1, halfbandStages: 1, gain: 1.995_262, outputRate: 176_400, ultrasonicFilter: false)
        let withLPF = DSDToPCMConverter(channels: 1, halfbandStages: 1, gain: 1.995_262, outputRate: 176_400, ultrasonicFilter: true)
        XCTAssertTrue(withLPF.ultrasonicActive)
        var pcmNoLPF = [[Float]](repeating: [], count: 1)
        var pcmLPF = [[Float]](repeating: [], count: 1)
        dsdRaw.withUnsafeBufferPointer { ptr in
            noLPF.process(interleaved: ptr.baseAddress!, packets: dsdRaw.count, lsbFirst: false, into: &pcmNoLPF)
            withLPF.process(interleaved: ptr.baseAddress!, packets: dsdRaw.count, lsbFirst: false, into: &pcmLPF)
        }
        let tail = pcmNoLPF[0].count / 2
        let removedEnergy = zip(pcmNoLPF[0][tail...], pcmLPF[0][tail...]).reduce(0.0) { acc, pair in
            let d = Double(pair.0 - pair.1)
            return acc + d * d
        }
        XCTAssertGreaterThan(removedEnergy, 1.0)
    }

    func testStereoDownmixHeadroomRoutingAndDoPRejection() throws {
        for chCount in [3, 4, 5, 6, 7, 8] {
            let nFrames = 256
            let fullScale = Array(repeating: [Float](repeating: 1.0, count: nFrames), count: chCount)
            let src = try StereoDownmixSource(inner: MockMultiSource(sampleRate: 48_000, channelData: fullScale))
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: AVAudioFrameCount(nFrames)))
            try src.read(into: buf)
            let outL = try XCTUnwrap(buf.floatChannelData)[0]
            let outR = try XCTUnwrap(buf.floatChannelData)[1]
            var peak: Float = 0
            for i in 0..<Int(buf.frameLength) {
                peak = max(peak, abs(outL[i]), abs(outR[i]))
            }
            XCTAssertEqual(src.downmixedFromChannels, chCount)
            XCTAssertGreaterThan(peak, 0.99)
            XCTAssertLessThanOrEqual(peak, 1.0001)
        }

        func singleCh6Out(channel chIdx: Int) throws -> (Float, Float) {
            var chs = Array(repeating: [Float](repeating: 0, count: 16), count: 6)
            chs[chIdx] = [Float](repeating: 1.0, count: 16)
            let src = try StereoDownmixSource(inner: MockMultiSource(sampleRate: 48_000, channelData: chs))
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: 16))
            try src.read(into: buf)
            let data = try XCTUnwrap(buf.floatChannelData)
            return (data[0][0], data[1][0])
        }
        let lfeOut = try singleCh6Out(channel: 3)
        let centerOut = try singleCh6Out(channel: 2)
        let lsOut = try singleCh6Out(channel: 4)
        let rsOut = try singleCh6Out(channel: 5)
        XCTAssertEqual(lfeOut.0, 0)
        XCTAssertEqual(lfeOut.1, 0)
        XCTAssertEqual(centerOut.0, centerOut.1, accuracy: 1e-6)
        XCTAssertGreaterThan(centerOut.0, 0)
        XCTAssertGreaterThan(lsOut.0, 0)
        XCTAssertEqual(lsOut.1, 0)
        XCTAssertEqual(rsOut.0, 0)
        XCTAssertGreaterThan(rsOut.1, 0)

        XCTAssertThrowsError(try StereoDownmixSource(inner: DoPMockSource()))
    }

    // MARK: - Helpers

    private func biquadSineGainDB(fs: Double, freq: Double) -> Double {
        let coeffs = DSDToPCMConverter.butterworth6Lowpass(cutoff: DSDToPCMConverter.ultrasonicCutoffHz, sampleRate: fs)
        var biquad = vDSP.Biquad(coefficients: coeffs, channelCount: 1, sectionCount: 3, ofType: Double.self)!
        let n = Int(fs * 0.1)
        let omega = 2.0 * Double.pi * freq / fs
        let input = (0..<n).map { sin(omega * Double($0)) }
        let output = biquad.apply(input: input)
        let skip = n / 2
        var inSq = 0.0
        var outSq = 0.0
        for i in skip..<n {
            inSq += input[i] * input[i]
            outSq += output[i] * output[i]
        }
        return 10.0 * log10(max(outSq, 1e-30) / max(inSq, 1e-30))
    }

    private func synthDSD64(packets: Int, freq: Double, amp: Double) -> [UInt8] {
        let dsdRate = 2_822_400.0
        var bytes = [UInt8](repeating: 0, count: packets)
        var integrator = 0.0
        var phase = 0.0
        let dPhase = 2.0 * Double.pi * freq / dsdRate
        for p in 0..<packets {
            var byte: UInt8 = 0
            for bit in 0..<8 {
                let x = amp * sin(phase)
                phase += dPhase
                let y = integrator >= 0 ? 1.0 : -1.0
                integrator += (x - y) * 0.5
                if y > 0 { byte |= UInt8(1 << (7 - bit)) }
            }
            bytes[p] = byte
        }
        return bytes
    }

    private func renderOfflineContour(_ contour: ISO226Loudness.Contour, sampleRate: Double = 48_000.0) throws -> [(totalDB: Double, shapeDB: Double)] {
        let length = 65_536
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let eq = AVAudioUnitEQ(numberOfBands: ISO226Loudness.bandCount)
        engine.attach(player)
        engine.attach(eq)
        engine.connect(player, to: eq, format: format)
        engine.connect(eq, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        defer { player.stop(); engine.stop() }

        func measure(active: Bool) throws -> [Double] {
            eq.setFilters(active ? contour.filters : [], preampDB: active ? contour.preampDB : 0, mapping: .warped, sampleRate: sampleRate)
            eq.bypass = !active
            eq.reset()
            let click = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
            click.frameLength = 1
            let clickPtr = try XCTUnwrap(click.floatChannelData)
            clickPtr[0][0] = 1
            let out = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: engine.manualRenderingMaximumFrameCount))
            player.stop()
            player.scheduleBuffer(click, completionHandler: nil)
            player.play()
            var ir: [Float] = []
            ir.reserveCapacity(length)
            while ir.count < length {
                let frames = AVAudioFrameCount(min(Int(out.frameCapacity), length - ir.count))
                let status = try engine.renderOffline(frames, to: out)
                guard status == .success, out.frameLength > 0, let d = out.floatChannelData else { break }
                ir.append(contentsOf: UnsafeBufferPointer(start: d[0], count: Int(out.frameLength)))
            }
            let half = length / 2
            let log2n = vDSP_Length(log2(Double(length)).rounded())
            let setup = try XCTUnwrap(vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)))
            defer { vDSP_destroy_fftsetup(setup) }
            var real = [Float](repeating: 0, count: half)
            var imag = [Float](repeating: 0, count: half)
            var mag = [Float](repeating: 0, count: half)
            real.withUnsafeMutableBufferPointer { r in
                imag.withUnsafeMutableBufferPointer { im in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: im.baseAddress!)
                    ir.withUnsafeBufferPointer { src in
                        src.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                    vDSP_zvabs(&split, 1, &mag, 1, vDSP_Length(half))
                }
            }
            return ISO226Loudness.bands.filter { $0.frequency >= 25.0 }.map { band in
                let bin = min(max(1, Int((band.frequency * Double(length) / sampleRate).rounded())), half - 1)
                return 20.0 * log10(max(Double(mag[bin]) / 2.0, 1e-12))
            }
        }

        let ref = try measure(active: false)
        let activeSpec = try measure(active: true)
        return zip(activeSpec, ref).map { active, base in
            let total = active - base
            return (totalDB: total, shapeDB: total - Double(contour.preampDB))
        }
    }
}

private final class MockMultiSource: PCMSource {
    let format: AVAudioFormat
    let length: AVAudioFramePosition
    let isDoP = false
    var nativeRate: Double { format.sampleRate }
    let isResampled = false
    let isDSDConversion = false
    private let channelData: [[Float]]
    private var pos = 0

    init(sampleRate: Double, channelData: [[Float]]) {
        let ch = AVAudioChannelCount(channelData.count)
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(ch))!
        self.format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: layout)
        self.channelData = channelData
        self.length = AVAudioFramePosition(channelData.first?.count ?? 0)
    }

    func read(into buffer: AVAudioPCMBuffer) throws {
        buffer.frameLength = 0
        let total = channelData.first?.count ?? 0
        let n = min(Int(buffer.frameCapacity), total - pos)
        guard n > 0, let dst = buffer.floatChannelData else { return }
        for c in 0..<channelData.count {
            channelData[c].withUnsafeBufferPointer { src in
                dst[c].update(from: src.baseAddress! + pos, count: n)
            }
        }
        pos += n
        buffer.frameLength = AVAudioFrameCount(n)
    }

    func seek(to frame: AVAudioFramePosition) throws {
        pos = max(0, min(Int(frame), channelData.first?.count ?? 0))
    }
}

private final class DoPMockSource: PCMSource {
    let format = AVAudioFormat(
        standardFormatWithSampleRate: 176_400,
        channelLayout: AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 6)!
    )
    let length: AVAudioFramePosition = 0
    let isDoP = true
    let nativeRate = 176_400.0
    let isResampled = false
    let isDSDConversion = false
    func read(into buffer: AVAudioPCMBuffer) throws {}
    func seek(to frame: AVAudioFramePosition) throws {}
}

/// Build 24: proves the "Bit-perfect" label instead of trusting the settings. Known samples are written to a file,
/// played through the app's own source, gain and node path (`PlaybackEngine.connectNodes`), and what comes out is
/// compared with the numbers that went in.
final class BitPerfectNullTests: XCTestCase {
    private static let frames = 48_000

    // MARK: Files with known samples

    /// Full-range noise with the largest and smallest values in it, from a fixed seed.
    private func noise(bits: Int, count: Int, seed: UInt64) -> [Int32] {
        var state = seed
        let top = Int32(1) << (bits - 1)
        var samples = (0..<count).map { _ -> Int32 in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int32(truncatingIfNeeded: Int64(bitPattern: state) >> (64 - bits))
        }
        samples[0] = top - 1
        samples[1] = -top
        samples[2] = 1
        samples[3] = -1
        samples[4] = 0
        return samples
    }

    private func le(_ value: Int, _ bytes: Int) -> [UInt8] {
        (0..<bytes).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    private func wav(_ channels: [[Int32]], rate: Int, bits: Int) -> Data {
        let bytes = bits / 8
        let count = channels[0].count
        let size = count * channels.count * bytes
        var d = Array("RIFF".utf8)
        d += le(36 + size, 4)
        d += Array("WAVEfmt ".utf8)
        d += le(16, 4)
        d += le(1, 2)
        d += le(channels.count, 2)
        d += le(rate, 4)
        d += le(rate * channels.count * bytes, 4)
        d += le(channels.count * bytes, 2)
        d += le(bits, 2)
        d += Array("data".utf8)
        d += le(size, 4)
        d.reserveCapacity(d.count + size)
        for i in 0..<count {
            for c in channels {
                for b in 0..<bytes { d.append(UInt8(truncatingIfNeeded: c[i] >> Int32(8 * b))) }
            }
        }
        return Data(d)
    }

    /// DSF: 1-bit data in blocks of 4096 bytes per channel, oldest bit lowest.
    private func dsf(_ channels: [[UInt8]], rate: Int) -> Data {
        let block = 4096
        precondition(channels[0].count % block == 0)
        let size = channels[0].count * channels.count
        var d = Array("DSD ".utf8)
        d += le(28, 8)
        d += le(28 + 52 + 12 + size, 8)
        d += le(0, 8)
        d += Array("fmt ".utf8)
        d += le(52, 8)
        d += le(1, 4)  // format version
        d += le(0, 4)  // DSD raw
        d += le(2, 4)  // stereo
        d += le(channels.count, 4)
        d += le(rate, 4)
        d += le(1, 4)  // bits per sample: oldest bit lowest
        d += le(channels[0].count * 8, 8)
        d += le(block, 4)
        d += le(0, 4)
        d += Array("data".utf8)
        d += le(12 + size, 8)
        for start in stride(from: 0, to: channels[0].count, by: block) {
            for c in channels { d += c[start..<start + block] }
        }
        return Data(d)
    }

    /// Writes into the music folder (where a song's path points), and removes it after the test.
    private func song(_ data: Data, ext: String, rate: Double, bits: Int?) throws -> Track {
        let name = "NullTest-\(UUID().uuidString).\(ext)"
        let url = LibraryStore.musicRoot.appendingPathComponent(name)
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return Track(relativePath: name, fileSize: Int64(data.count), modified: Date(), duration: 1,
                     sampleRate: rate, bitDepth: bits, channels: 2, formatName: ext.uppercased())
    }

    /// The same samples as FLAC, encoded by Apple's encoder.
    private func flac(fromWAV wav: Data, rate: Double, bits: Int) throws -> Data {
        let dir = FileManager.default.temporaryDirectory
        let input = dir.appendingPathComponent("\(UUID().uuidString).wav")
        let output = dir.appendingPathComponent("\(UUID().uuidString).flac")
        defer {
            try? FileManager.default.removeItem(at: input)
            try? FileManager.default.removeItem(at: output)
        }
        try wav.write(to: input)
        let source = try AVAudioFile(forReading: input, commonFormat: .pcmFormatInt32, interleaved: true)
        do {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: rate,
                                           AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: bits]
            let target = try AVAudioFile(forWriting: output, settings: settings, commonFormat: .pcmFormatInt32,
                                         interleaved: true)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source.processingFormat,
                                                        frameCapacity: AVAudioFrameCount(source.length)))
            try source.read(into: buffer)
            try target.write(from: buffer)
        }
        return try Data(contentsOf: output)
    }

    // MARK: Rendering

    private func processing(eq: [EQFilter] = [], preamp: Float = 0) -> ProcessingSettings {
        ProcessingSettings(eqFilters: eq, eqPreampDB: preamp, eqName: "", eqBandwidthMapping: .warped,
                           replayGainMode: .off, replayGainPreampDB: 0, replayGainFallbackDB: 0,
                           replayGainPreventClipping: true)
    }

    /// Plays `sources` one after another (gapless, as the app does) and returns every sample that comes out.
    private func render(_ sources: [PCMSource], gain: Float = 1, processing: ProcessingSettings,
                        mixerVolume: Float = 1) throws -> [[Float]] {
        let format = sources[0].format
        let isDoP = sources[0].isDoP
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        let nodes = PlaybackEngine.connectNodes(in: engine, format: format, outputFormat: engine.manualRenderingFormat)
        engine.mainMixerNode.outputVolume = mixerVolume
        PlaybackEngine.applyEQ(processing, to: nodes.eq, isDoP: isDoP, rate: format.sampleRate)
        PlaybackEngine.applyLoudnessEQ(processing, to: nodes.loudnessEQ, isDoP: isDoP, rate: format.sampleRate)
        try engine.start()
        defer { nodes.player.stop(); engine.stop() }
        var total = 0
        for source in sources {
            while true {
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 11_025))
                try source.read(into: buffer)
                if buffer.frameLength == 0 { break }
                PlaybackEngine.applyGain(gain, to: buffer, isDoP: isDoP)
                nodes.player.scheduleBuffer(buffer, completionHandler: nil)
                total += Int(buffer.frameLength)
            }
        }
        nodes.player.play()
        let out = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096))
        var result = [[Float]](repeating: [], count: Int(format.channelCount))
        while result[0].count < total {
            let status = try engine.renderOffline(AVAudioFrameCount(min(4096, total - result[0].count)), to: out)
            guard status == .success, out.frameLength > 0, let data = out.floatChannelData else {
                XCTFail("Rendering stopped: \(status.rawValue)")
                break
            }
            for c in result.indices {
                result[c].append(contentsOf: UnsafeBufferPointer(start: data[c], count: Int(out.frameLength)))
            }
        }
        return result
    }

    /// Largest difference, in steps of the file's own bit depth. 0 means every sample is the same number.
    private func worstError(_ out: [[Float]], _ expected: [[Int32]], bits: Int) -> Double {
        let scale = Double(Int64(1) << (bits - 1))
        var worst = 0.0
        for (o, e) in zip(out, expected) {
            guard o.count == e.count else { return .infinity }
            for i in e.indices { worst = max(worst, abs(Double(o[i]) * scale - Double(e[i]))) }
        }
        return worst
    }

    /// The source and gain the player itself would choose for this song at the file's own rate.
    private func playerSource(_ track: Track, outputRate: Double) throws -> (source: PCMSource, gain: Float) {
        let settings = AppSettings.shared
        let saved = (settings.replayGainMode, settings.upsampleMode, settings.wirelessHeadroom)
        defer { (settings.replayGainMode, settings.upsampleMode, settings.wirelessHeadroom) = saved }
        settings.replayGainMode = .off
        settings.upsampleMode = .off
        settings.wirelessHeadroom = false
        let up = PlayerController(settings: settings).makeUpcoming(QueueEntry(track: track), after: nil)
        return (try up.makeSource(outputRate, 2, false), up.gain)
    }

    // MARK: Tests

    func testPCMFilesComeOutBitForBit() throws {
        for (rate, bits) in [(44_100, 16), (48_000, 24), (96_000, 24), (192_000, 24)] {
            let samples = [noise(bits: bits, count: Self.frames, seed: 1), noise(bits: bits, count: Self.frames, seed: 2)]
            let wavData = wav(samples, rate: rate, bits: bits)
            for (ext, data) in [("wav", wavData), ("flac", try flac(fromWAV: wavData, rate: Double(rate), bits: bits))] {
                let track = try song(data, ext: ext, rate: Double(rate), bits: bits)
                let (source, gain) = try playerSource(track, outputRate: Double(rate))
                XCTAssertEqual(gain, 1)
                XCTAssertFalse(source.isResampled)
                let out = try render([source], gain: gain, processing: processing())
                XCTAssertEqual(worstError(out, samples, bits: bits), 0, "\(ext) \(bits)-bit \(rate) Hz")
            }
        }
    }

    func testTwoSongsInARowHaveNoGapAndNoChange() throws {
        let first = [noise(bits: 24, count: 30_001, seed: 3), noise(bits: 24, count: 30_001, seed: 4)]
        let second = [noise(bits: 24, count: 20_003, seed: 5), noise(bits: 24, count: 20_003, seed: 6)]
        let sources = try [first, second].map { part in
            try playerSource(try song(wav(part, rate: 96_000, bits: 24), ext: "wav", rate: 96_000, bits: 24),
                             outputRate: 96_000).source
        }
        let out = try render(sources, processing: processing())
        XCTAssertEqual(worstError(out, [first[0] + second[0], first[1] + second[1]], bits: 24), 0)
    }

    func testDoPKeepsEveryDSDBitAndItsMarkers() throws {
        let bytes = 4096 * 8
        let channels = [7, 8].map { seed in noise(bits: 8, count: bytes, seed: seed).map { UInt8(truncatingIfNeeded: $0) } }
        let track = try song(dsf(channels, rate: 2_822_400), ext: "dsf", rate: 2_822_400, bits: 1)
        let source = try DecoderPCMSource.dop(url: track.url)
        XCTAssertEqual(source.format.sampleRate, 176_400)
        // EQ and gain are on: a DoP stream must pass them by untouched.
        let out = try render([source], gain: 0.5, processing: processing(eq: EQFilter.graphic(gains: Array(repeating: 6, count: 10)), preamp: -6))
        XCTAssertEqual(out[0].count, bytes / 2)
        for (c, channel) in channels.enumerated() {
            var markers = Set<String>()
            var wrong = 0
            for i in out[c].indices {
                let value = Double(out[c][i]) * 8_388_608
                XCTAssertEqual(value, value.rounded())
                let word = UInt32(bitPattern: Int32(value)) & 0xFF_FFFF
                markers.insert("\(i % 2)-\(String(word >> 16, radix: 16))")
                // In DoP the oldest bit is the highest; in a DSF file it is the lowest.
                let expected = UInt32(channel[2 * i].bitReversed) << 8 | UInt32(channel[2 * i + 1].bitReversed)
                if word & 0xFFFF != expected { wrong += 1 }
            }
            XCTAssertEqual(wrong, 0, "channel \(c)")
            XCTAssertTrue(markers == ["0-5", "1-fa"] || markers == ["0-fa", "1-5"], "\(markers)")
        }
    }

    /// The test must be able to fail: anything that changes the sound has to show.
    func testEveryChangeOfTheSoundIsCaught() throws {
        let samples = [noise(bits: 24, count: Self.frames, seed: 9), noise(bits: 24, count: Self.frames, seed: 10)]
        let track = try song(wav(samples, rate: 96_000, bits: 24), ext: "wav", rate: 96_000, bits: 24)
        func error(gain: Float = 1, processing p: ProcessingSettings, volume: Float = 1) throws -> Double {
            worstError(try render([try playerSource(track, outputRate: 96_000).source], gain: gain, processing: p,
                                  mixerVolume: volume), samples, bits: 24)
        }
        XCTAssertEqual(try error(processing: processing()), 0)
        XCTAssertGreaterThan(try error(processing: processing(eq: EQFilter.graphic(gains: [0, 0, 0, 0, 0, 1, 0, 0, 0, 0]))), 1)
        XCTAssertGreaterThan(try error(gain: Float(pow(10, 1.0 / 20)), processing: processing()), 1)
        XCTAssertGreaterThan(try error(processing: processing(), volume: 0.99), 1)
        // One sample, one step of 24 bits.
        var nearly = samples
        nearly[0][20_000] ^= 1
        let out = try render([try playerSource(track, outputRate: 96_000).source], processing: processing())
        XCTAssertEqual(worstError(out, nearly, bits: 24), 1)
    }
}

private extension UInt8 {
    var bitReversed: UInt8 {
        var v = self, r: UInt8 = 0
        for _ in 0..<8 { r = r << 1 | v & 1; v >>= 1 }
        return r
    }
}
