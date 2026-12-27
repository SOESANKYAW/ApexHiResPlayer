import Accelerate
import AVFoundation
import SFBAudioEngine

/// Something that delivers Float32, non-interleaved PCM in `format`.
///
/// All sources are used only from the playback engine's serial audio queue.
protocol PCMSource: AnyObject {
    /// Float32, non-interleaved ("standard") format of the frames this source delivers.
    var format: AVAudioFormat { get }
    /// Total length in frames of `format`, or a negative number when unknown.
    var length: AVAudioFramePosition { get }
    /// True when the frames are DoP (DSD over PCM) and must reach the DAC unchanged.
    var isDoP: Bool { get }
    /// Rate of the audio before any sample rate conversion done by this app.
    var nativeRate: Double { get }
    /// True when this app converts the sample rate (only when the output cannot run at `nativeRate`).
    var isResampled: Bool { get }
    /// True when the audio is DSD converted to PCM.
    var isDSDConversion: Bool { get }
    /// Fills `buffer` (up to its capacity). `buffer.frameLength == 0` after the call means end of stream.
    func read(into buffer: AVAudioPCMBuffer) throws
    /// Seeks to a frame of `format`.
    func seek(to frame: AVAudioFramePosition) throws
    /// Original channel count when downmixed to stereo inside the app, or 0 otherwise.
    var downmixedFromChannels: Int { get }
    /// True when the 50 kHz Scarlet Book ultrasonic filter is active on DSD → PCM output.
    var dsdUltrasonicFiltered: Bool { get }
    /// Compressed codec decoded inside the app before playback (for example "DTS-ES 6.1"), or nil for PCM / DSD.
    var decodedCodec: String? { get }
}

extension PCMSource {
    var downmixedFromChannels: Int { 0 }
    var dsdUltrasonicFiltered: Bool { false }
    var decodedCodec: String? { nil }
}

enum PCMSourceError: LocalizedError {
    case unsupportedFormat(String)
    case conversionFailed(String)
    case dtsInWAV

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let s): return "Unsupported format: \(s)"
        case .conversionFailed(let s): return "Conversion failed: \(s)"
        case .dtsInWAV:
            return "This WAV holds DTS surround sound (from a DTS CD), and the DTS decoder could not read it. "
                + "Convert it to FLAC on a Mac (for example with ffmpeg) to play it here."
        }
    }
}

/// Finds DTS surround hidden in a WAV ("DTS CD" rips). The header says 16-bit stereo PCM, but the data is a
/// compressed DTS stream, which every player that trusts the header plays as loud white noise.
enum CompressedWAVCheck {
    /// DTS frame sync words as they appear in a 16-bit little-endian WAV: 14-bit and 16-bit packing.
    private static let syncWords: [[UInt8]] = [
        [0xFF, 0x1F, 0x00, 0xE8],  // 14-bit, little-endian (the usual DTS CD layout)
        [0xFE, 0x7F, 0x01, 0x80],  // 16-bit, little-endian
        [0x1F, 0xFF, 0xE8, 0x00],  // 14-bit, big-endian
        [0x7F, 0xFE, 0x80, 0x01],  // 16-bit, big-endian
    ]

    static func isDTS(_ url: URL) -> Bool {
        guard ["wav", "wave"].contains(url.pathExtension.lowercased()),
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 1 << 17), head.count > 12 else { return false }
        let bytes = [UInt8](head)
        guard Array(bytes[0..<4]) == [0x52, 0x49, 0x46, 0x46], Array(bytes[8..<12]) == [0x57, 0x41, 0x56, 0x45] else {
            return false  // not "RIFF....WAVE"
        }
        // Walk the chunks to the 16-bit stereo PCM data.
        var pos = 12
        var isPlain16BitStereo = false
        while pos + 8 <= bytes.count {
            let id = String(decoding: bytes[pos..<pos + 4], as: UTF8.self)
            let size = Int(bytes[pos + 4]) | Int(bytes[pos + 5]) << 8 | Int(bytes[pos + 6]) << 16 | Int(bytes[pos + 7]) << 24
            let body = pos + 8
            if id == "fmt ", body + 16 <= bytes.count {
                let tag = Int(bytes[body]) | Int(bytes[body + 1]) << 8
                let channels = Int(bytes[body + 2]) | Int(bytes[body + 3]) << 8
                let bits = Int(bytes[body + 14]) | Int(bytes[body + 15]) << 8
                isPlain16BitStereo = (tag == 1 || tag == 0xFFFE) && channels == 2 && bits == 16
            } else if id == "data" {
                guard isPlain16BitStereo else { return false }
                let data = bytes[body..<min(bytes.count, body + 65_536)]
                return syncWords.contains { count($0, in: data) >= 3 }
            }
            pos = body + size + (size & 1)
        }
        return false
    }

    private static func count(_ word: [UInt8], in data: ArraySlice<UInt8>) -> Int {
        var n = 0
        var i = data.startIndex
        let end = data.endIndex - word.count
        while i <= end {
            if data[i] == word[0] && data[i + 1] == word[1] && data[i + 2] == word[2] && data[i + 3] == word[3] {
                n += 1
                if n >= 3 { return n }
                i += 4
            } else {
                i += 1
            }
        }
        return n
    }
}

/// Makes the Float32 non-interleaved format AVAudioEngine works in natively.
func makeStandardFormat(sampleRate: Double, channels: AVAudioChannelCount, layout: AVAudioChannelLayout?) -> AVAudioFormat? {
    if let layout, layout.channelCount == channels, channels > 2 {
        return AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: layout)
    }
    if channels <= 2 {
        return AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)
    }
    // Multichannel without a layout: describe it as discrete channels.
    guard let discrete = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)) else { return nil }
    return AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: discrete)
}

/// Copies `count` frames from `src` (starting at `srcOffset`) to the end of `dst`.
func appendFrames(from src: AVAudioPCMBuffer, srcOffset: Int, count: Int, to dst: AVAudioPCMBuffer) {
    guard count > 0, let s = src.floatChannelData, let d = dst.floatChannelData else { return }
    let channels = Int(min(src.format.channelCount, dst.format.channelCount))
    let start = Int(dst.frameLength)
    for c in 0..<channels {
        (d[c] + start).update(from: s[c] + srcOffset, count: count)
    }
    dst.frameLength = AVAudioFrameCount(start + count)
}

// MARK: - PCM decoders (FLAC, ALAC, WAV, AIFF, MP3, AAC, APE, WavPack, Opus, ... and DoP)

/// Wraps any SFBAudioEngine PCM decoder and turns its output into standard Float32.
///
/// Integer to Float32 conversion is exact for 16 and 24-bit audio (Float32 has a 24-bit mantissa),
/// so this step does not change the signal.
final class DecoderPCMSource: PCMSource {
    let format: AVAudioFormat
    let isDoP: Bool
    var nativeRate: Double { format.sampleRate }
    var isResampled: Bool { false }
    var isDSDConversion: Bool { false }
    private let decoder: any PCMDecoding
    private let converter: AVAudioConverter?
    private var decodeBuffer: AVAudioPCMBuffer?

    var length: AVAudioFramePosition { decoder.length }

    init(decoder: any PCMDecoding, isDoP: Bool = false) throws {
        if !decoder.isOpen {
            try decoder.open()
        }
        self.decoder = decoder
        self.isDoP = isDoP
        let pf = decoder.processingFormat
        guard let std = makeStandardFormat(sampleRate: pf.sampleRate, channels: pf.channelCount, layout: pf.channelLayout) else {
            throw PCMSourceError.unsupportedFormat("\(pf)")
        }
        format = std
        if pf.commonFormat == .pcmFormatFloat32 && !pf.isInterleaved {
            converter = nil
        } else {
            guard let conv = AVAudioConverter(from: pf, to: std) else {
                throw PCMSourceError.unsupportedFormat("Cannot convert \(pf)")
            }
            conv.dither = false
            converter = conv
        }
    }

    /// DSD sent unchanged, packed in 24-bit PCM frames (DoP).
    static func dop(url: URL) throws -> DecoderPCMSource {
        try DecoderPCMSource(decoder: try DoPDecoder(url: url), isDoP: true)
    }

    func read(into buffer: AVAudioPCMBuffer) throws {
        buffer.frameLength = 0
        let frames = buffer.frameCapacity
        if decodeBuffer == nil || decodeBuffer!.frameCapacity < frames {
            decodeBuffer = AVAudioPCMBuffer(pcmFormat: decoder.processingFormat, frameCapacity: frames)
        }
        guard let decodeBuffer else { return }
        try decoder.decode(into: decodeBuffer, length: frames)
        if decodeBuffer.frameLength == 0 { return }
        if let converter {
            try converter.convert(to: buffer, from: decodeBuffer)
        } else {
            appendFrames(from: decodeBuffer, srcOffset: 0, count: Int(decodeBuffer.frameLength), to: buffer)
        }
    }

    func seek(to frame: AVAudioFramePosition) throws {
        guard decoder.supportsSeeking else { return }
        try decoder.seek(to: max(0, min(frame, max(0, decoder.length - 1))))
        converter?.reset()
    }
}

// MARK: - High quality sample rate conversion (only used when the output cannot run at the file's rate)

final class ResamplingSource: PCMSource {
    let format: AVAudioFormat
    var isDoP: Bool { false }
    var nativeRate: Double { inner.nativeRate }
    var isResampled: Bool { true }
    var isDSDConversion: Bool { inner.isDSDConversion }
    var downmixedFromChannels: Int { inner.downmixedFromChannels }
    var dsdUltrasonicFiltered: Bool { inner.dsdUltrasonicFiltered }
    var decodedCodec: String? { inner.decodedCodec }
    private let inner: PCMSource
    private let converter: AVAudioConverter
    private let inputBuffer: AVAudioPCMBuffer
    private let ratio: Double
    private var innerEOF = false
    private var finished = false
    private var lastError: Error?

    var length: AVAudioFramePosition {
        inner.length < 0 ? -1 : AVAudioFramePosition((Double(inner.length) * ratio).rounded())
    }

    init(inner: PCMSource, outputRate: Double) throws {
        self.inner = inner
        let inFormat = inner.format
        guard let out = makeStandardFormat(sampleRate: outputRate, channels: inFormat.channelCount, layout: inFormat.channelLayout),
              let conv = AVAudioConverter(from: inFormat, to: out),
              let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 8192) else {
            throw PCMSourceError.unsupportedFormat("Cannot resample \(inFormat.sampleRate) Hz to \(outputRate) Hz")
        }
        // The best converter Core Audio has: "Mastering" algorithm at maximum quality.
        conv.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        conv.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        conv.dither = false
        format = out
        converter = conv
        inputBuffer = inBuf
        ratio = outputRate / inFormat.sampleRate
    }

    func read(into buffer: AVAudioPCMBuffer) throws {
        buffer.frameLength = 0
        if finished { return }
        var error: NSError?
        let status = converter.convert(to: buffer, error: &error) { [self] _, outStatus in
            if innerEOF {
                outStatus.pointee = .endOfStream
                return nil
            }
            do {
                try inner.read(into: inputBuffer)
            } catch {
                lastError = error
                innerEOF = true
                outStatus.pointee = .endOfStream
                return nil
            }
            if inputBuffer.frameLength == 0 {
                innerEOF = true
                outStatus.pointee = .endOfStream
                return nil
            }
            outStatus.pointee = .haveData
            return inputBuffer
        }
        if let lastError {
            self.lastError = nil
            throw lastError
        }
        switch status {
        case .error:
            throw error ?? PCMSourceError.conversionFailed("resampler")
        case .endOfStream:
            finished = true
        default:
            break
        }
    }

    func seek(to frame: AVAudioFramePosition) throws {
        try inner.seek(to: AVAudioFramePosition(Double(frame) / ratio))
        converter.reset()
        innerEOF = false
        finished = false
    }
}

// MARK: - DSD converted to PCM inside the app

final class DSDPCMSource: PCMSource {
    let format: AVAudioFormat
    var isDoP: Bool { false }
    var nativeRate: Double { format.sampleRate }
    var isResampled: Bool { false }
    var isDSDConversion: Bool { true }
    let dsdUltrasonicFiltered: Bool
    private let decoder: DSDDecoder
    private let converter: DSDToPCMConverter
    private let dsdBuffer: AVAudioCompressedBuffer
    private let lsbFirst: Bool
    private let channelCount: Int
    /// DSD bytes (per channel) per output PCM frame.
    private let bytesPerFrame: Int
    private var fifo: [[Float]]
    private var fifoRead = 0
    private var decoderEOF = false

    var length: AVAudioFramePosition {
        decoder.count < 0 ? -1 : decoder.count / AVAudioFramePosition(bytesPerFrame)
    }

    /// - Parameter targetRate: preferred PCM rate; the nearest rate reachable by halving DSD rate / 8 is used.
    init(url: URL, targetRate: Double, gainDB: Double, ultrasonicFilter: Bool = false) throws {
        let dec = try DSDDecoder(url: url)
        try dec.open()
        decoder = dec
        let pf = dec.processingFormat
        let dsdRate = pf.sampleRate
        channelCount = Int(pf.channelCount)
        lsbFirst = (pf.streamDescription.pointee.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0

        // DSD rate / 8 is the first-stage rate (352.8 kHz for DSD64). Then halve until <= targetRate.
        var stages = 0
        var rate = dsdRate / 8
        while rate > targetRate * 1.01 && stages < 6 {
            rate /= 2
            stages += 1
        }
        bytesPerFrame = 1 << stages
        guard let std = makeStandardFormat(sampleRate: rate, channels: pf.channelCount, layout: pf.channelLayout) else {
            throw PCMSourceError.unsupportedFormat("DSD with \(channelCount) channels")
        }
        format = std
        converter = DSDToPCMConverter(channels: channelCount, halfbandStages: stages, gain: Float(pow(10, gainDB / 20)),
                                      outputRate: rate, ultrasonicFilter: ultrasonicFilter)
        dsdUltrasonicFiltered = converter.ultrasonicActive
        dsdBuffer = AVAudioCompressedBuffer(format: pf, packetCapacity: 32768, maximumPacketSize: channelCount)
        fifo = Array(repeating: [], count: channelCount)
    }

    private var fifoCount: Int { (fifo.first?.count ?? 0) - fifoRead }

    func read(into buffer: AVAudioPCMBuffer) throws {
        buffer.frameLength = 0
        let wanted = Int(buffer.frameCapacity)
        while fifoCount < wanted && !decoderEOF {
            try decoder.decode(into: dsdBuffer, count: dsdBuffer.packetCapacity)
            let packets = Int(dsdBuffer.packetCount)
            if packets == 0 {
                decoderEOF = true
                break
            }
            compactFifo()
            let bytes = dsdBuffer.data.assumingMemoryBound(to: UInt8.self)
            converter.process(interleaved: bytes, packets: packets, lsbFirst: lsbFirst, into: &fifo)
        }
        let n = min(wanted, fifoCount)
        guard n > 0, let out = buffer.floatChannelData else { return }
        for c in 0..<min(channelCount, Int(buffer.format.channelCount)) {
            fifo[c].withUnsafeBufferPointer { src in
                out[c].update(from: src.baseAddress! + fifoRead, count: n)
            }
        }
        fifoRead += n
        buffer.frameLength = AVAudioFrameCount(n)
    }

    private func compactFifo() {
        guard fifoRead > 0 else { return }
        for c in 0..<fifo.count {
            fifo[c].removeFirst(fifoRead)
        }
        fifoRead = 0
    }

    func seek(to frame: AVAudioFramePosition) throws {
        let packet = max(0, frame) * AVAudioFramePosition(bytesPerFrame)
        try decoder.seek(to: min(packet, max(0, decoder.count - 1)))
        converter.reset()
        for c in 0..<fifo.count { fifo[c].removeAll(keepingCapacity: true) }
        fifoRead = 0
        decoderEOF = false
    }
}

// MARK: - CUE sheet tracks: a time range of a bigger file

/// Plays `start ..< end` (seconds) of another source, so a CUE track behaves like its own file.
/// Gapless between CUE tracks works for free: the next track starts on the frame where this one stops.
final class RegionSource: PCMSource {
    var format: AVAudioFormat { inner.format }
    var isDoP: Bool { inner.isDoP }
    var nativeRate: Double { inner.nativeRate }
    var isResampled: Bool { inner.isResampled }
    var isDSDConversion: Bool { inner.isDSDConversion }
    var downmixedFromChannels: Int { inner.downmixedFromChannels }
    var dsdUltrasonicFiltered: Bool { inner.dsdUltrasonicFiltered }
    var decodedCodec: String? { inner.decodedCodec }
    let length: AVAudioFramePosition
    private let inner: PCMSource
    private let startFrame: AVAudioFramePosition
    private var position: AVAudioFramePosition = 0

    init(inner: PCMSource, start: Double, end: Double?) throws {
        self.inner = inner
        let rate = inner.format.sampleRate
        // DoP markers alternate every frame; keep the region on an even frame so the pattern stays intact.
        func frame(_ seconds: Double) -> AVAudioFramePosition {
            var f = AVAudioFramePosition((seconds * rate).rounded())
            if inner.isDoP { f -= f % 2 }
            return max(0, f)
        }
        startFrame = frame(start)
        let total = inner.length
        var endFrame = end.map(frame) ?? total
        if total > 0 { endFrame = min(endFrame, total) }
        length = endFrame >= 0 ? max(0, endFrame - startFrame) : -1
        if startFrame > 0 { try inner.seek(to: startFrame) }
    }

    func read(into buffer: AVAudioPCMBuffer) throws {
        buffer.frameLength = 0
        if length >= 0 && position >= length { return }
        try inner.read(into: buffer)
        if length >= 0 {
            let remaining = length - position
            if AVAudioFramePosition(buffer.frameLength) > remaining {
                buffer.frameLength = AVAudioFrameCount(max(0, remaining))
            }
        }
        position += AVAudioFramePosition(buffer.frameLength)
    }

    func seek(to frame: AVAudioFramePosition) throws {
        var f = max(0, length >= 0 ? min(frame, max(0, length - 1)) : frame)
        if inner.isDoP { f -= f % 2 }
        try inner.seek(to: startFrame + f)
        position = f
    }
}

// MARK: - Multichannel → stereo downmix with safe headroom

/// Folds multichannel PCM (> 2 channels) down to stereo using ITU-R BS.775-3 / ATSC A/52 weights
/// normalized so sum(|w|) <= 1.0 on both output channels (guaranteed zero clipping). LFE is omitted per spec.
final class StereoDownmixSource: PCMSource {
    let format: AVAudioFormat
    let downmixedFromChannels: Int
    var isDoP: Bool { false }
    var nativeRate: Double { inner.nativeRate }
    var isResampled: Bool { inner.isResampled }
    var isDSDConversion: Bool { inner.isDSDConversion }
    var dsdUltrasonicFiltered: Bool { inner.dsdUltrasonicFiltered }
    var decodedCodec: String? { inner.decodedCodec }
    var length: AVAudioFramePosition { inner.length }

    private let inner: PCMSource
    private let leftWeights: [Float]
    private let rightWeights: [Float]
    private var inputBuffer: AVAudioPCMBuffer?

    init(inner: PCMSource) throws {
        let channels = Int(inner.format.channelCount)
        guard channels > 2, !inner.isDoP,
              let stereo = AVAudioFormat(standardFormatWithSampleRate: inner.format.sampleRate, channels: 2) else {
            throw PCMSourceError.unsupportedFormat("Cannot downmix \(channels)-channel \(inner.isDoP ? "DoP" : "PCM")")
        }
        self.inner = inner
        self.format = stereo
        self.downmixedFromChannels = channels
        let m = StereoDownmixSource.matrix(forChannels: channels)
        self.leftWeights = m.left
        self.rightWeights = m.right
    }

    /// ITU-R BS.775-3 / WAVE-FLAC channel order downmix coefficients, normalized by the same scalar
    /// across L and R so stereo balance stays exact and max(|L|, |R|) <= 1.0 for any full-scale input.
    static func matrix(forChannels count: Int) -> (left: [Float], right: [Float]) {
        let c: Float = 0.707_106_78 // 1 / sqrt(2)
        let rawL: [Float]
        let rawR: [Float]
        switch count {
        case 3: // L, R, C
            rawL = [1, 0, c]
            rawR = [0, 1, c]
        case 4: // L, R, Ls, Rs
            rawL = [1, 0, c, 0]
            rawR = [0, 1, 0, c]
        case 5: // L, R, C, Ls, Rs
            rawL = [1, 0, c, c, 0]
            rawR = [0, 1, c, 0, c]
        case 6: // 5.1: L, R, C, LFE, Ls, Rs
            rawL = [1, 0, c, 0, c, 0]
            rawR = [0, 1, c, 0, 0, c]
        case 7: // 6.1: L, R, C, LFE, Bc, Ls, Rs
            rawL = [1, 0, c, 0, 0.5, c, 0]
            rawR = [0, 1, c, 0, 0.5, 0, c]
        case 8: // 7.1: L, R, C, LFE, Lb, Rb, Ls, Rs
            rawL = [1, 0, c, 0, c, 0, c, 0]
            rawR = [0, 1, c, 0, 0, c, 0, c]
        default:
            rawL = (0..<count).map { $0 % 2 == 0 ? 1 : 0 }
            rawR = (0..<count).map { $0 % 2 == 1 ? 1 : 0 }
        }
        let sumL = rawL.reduce(Float(0)) { $0 + abs($1) }
        let sumR = rawR.reduce(Float(0)) { $0 + abs($1) }
        let norm = 1.0 / max(sumL, sumR, 1)
        return (rawL.map { $0 * norm }, rawR.map { $0 * norm })
    }

    func read(into buffer: AVAudioPCMBuffer) throws {
        buffer.frameLength = 0
        let frames = buffer.frameCapacity
        if inputBuffer == nil || inputBuffer!.frameCapacity < frames {
            inputBuffer = AVAudioPCMBuffer(pcmFormat: inner.format, frameCapacity: frames)
        }
        guard let inputBuffer else { return }
        try inner.read(into: inputBuffer)
        let n = inputBuffer.frameLength
        guard n > 0, let src = inputBuffer.floatChannelData, let dst = buffer.floatChannelData else { return }
        let len = vDSP_Length(n)
        vDSP_vclr(dst[0], 1, len)
        vDSP_vclr(dst[1], 1, len)
        let chCount = min(downmixedFromChannels, Int(inputBuffer.format.channelCount))
        for ch in 0..<chCount {
            var wl = leftWeights[ch]
            if wl != 0 {
                vDSP_vsma(src[ch], 1, &wl, dst[0], 1, dst[0], 1, len)
            }
            var wr = rightWeights[ch]
            if wr != 0 {
                vDSP_vsma(src[ch], 1, &wr, dst[1], 1, dst[1], 1, len)
            }
        }
        buffer.frameLength = n
    }

    func seek(to frame: AVAudioFramePosition) throws {
        try inner.seek(to: frame)
    }
}
