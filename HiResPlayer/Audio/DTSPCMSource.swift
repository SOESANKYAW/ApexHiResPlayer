import AVFoundation
import FFmpegDTS

/// Plays the DTS surround stream inside a "DTS CD" WAV (DTS Coherent Acoustics packed in 14- or 16-bit PCM words)
/// by decoding it with the bundled FFmpeg DTS decoder (Vendor/FFmpegDTS, LGPL). Delivers every channel at the
/// stream's own rate, in WAV/SMPTE order (L, R, C, LFE, ...), so `StereoDownmixSource` folds 5.1 / 6.1 to stereo.
final class DTSPCMSource: PCMSource {
    let format: AVAudioFormat
    let length: AVAudioFramePosition
    var isDoP: Bool { false }
    var nativeRate: Double { format.sampleRate }
    var isResampled: Bool { false }
    var isDSDConversion: Bool { false }
    /// "DTS-ES 6.1", "DTS 5.1", ...
    let decodedCodec: String?

    private let handle: FileHandle
    private let dataStart: UInt64
    private let dataSize: UInt64
    /// Bytes of the data chunk already handed to the decoder.
    private var readOffset: UInt64 = 0
    private var inputEOF = false
    private let decoder: OpaquePointer
    /// Byte offset of the first DTS frame in the data chunk, and bytes / samples per DTS frame (CBR, as on DTS CDs).
    private let firstFrameOffset: UInt64
    private let frameBytes: UInt64
    private let frameSamples: Int

    private static let readChunk = 32_768
    /// DTS frames decoded and discarded before a seek target.
    static let seekPreRollFrames = 4

    init(url: URL) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw PCMSourceError.unsupportedFormat("Cannot open \(url.lastPathComponent)")
        }
        guard let data = try? DTSPCMSource.dataChunk(handle) else {
            try? handle.close()
            throw PCMSourceError.unsupportedFormat("Not a RIFF/WAVE file")
        }
        guard let decoder = hr_dts_create() else {
            try? handle.close()
            throw PCMSourceError.conversionFailed("DTS decoder unavailable")
        }
        self.handle = handle
        self.decoder = decoder
        dataStart = data.start
        dataSize = data.size

        // Frame spacing from the sync words at the start (a DTS CD is constant bit rate).
        try handle.seek(toOffset: dataStart)
        let head = [UInt8](handle.readData(ofLength: Int(min(dataSize, 262_144))))
        let syncs = DTSPCMSource.syncOffsets(head, limit: 3)
        firstFrameOffset = UInt64(syncs.first ?? 0)
        frameBytes = syncs.count >= 2 ? UInt64(syncs[1] - syncs[0]) : 0

        // Decode until the first frame tells the channel count, rate and frame size.
        try handle.seek(toOffset: dataStart)
        var probeOK = false
        while !probeOK {
            guard Self.feed(handle: handle, decoder: decoder, dataSize: dataSize, offset: &readOffset, eof: &inputEOF) else { break }
            probeOK = hr_dts_available(decoder) > 0
        }
        let channels = Int(hr_dts_channels(decoder))
        let rate = Double(hr_dts_sample_rate(decoder))
        frameSamples = Int(hr_dts_frame_samples(decoder))
        guard probeOK, channels > 0, rate > 0, frameSamples > 0,
              let fmt = makeStandardFormat(sampleRate: rate, channels: AVAudioChannelCount(channels),
                                           layout: DTSPCMSource.layout(forChannels: channels)) else {
            hr_dts_destroy(decoder)
            try? handle.close()
            throw PCMSourceError.conversionFailed("No DTS audio found in \(url.lastPathComponent)")
        }
        format = fmt
        var desc = [CChar](repeating: 0, count: 64)
        decodedCodec = String(cString: hr_dts_describe(decoder, &desc, Int32(desc.count)))
        if frameBytes > 0 {
            let frames = (dataSize - min(dataSize, firstFrameOffset)) / frameBytes
            length = AVAudioFramePosition(frames) * AVAudioFramePosition(frameSamples)
        } else {
            // Unknown spacing: a DTS CD fills the WAV at the same 44.1 kHz frame rate as the PCM it replaces.
            length = AVAudioFramePosition(Double(dataSize / 4) * rate / 44_100)
        }
    }

    deinit {
        hr_dts_destroy(decoder)
        try? handle.close()
    }

    func read(into buffer: AVAudioPCMBuffer) throws {
        buffer.frameLength = 0
        let wanted = Int(buffer.frameCapacity)
        while Int(hr_dts_available(decoder)) < wanted && !inputEOF {
            guard Self.feed(handle: handle, decoder: decoder, dataSize: dataSize, offset: &readOffset, eof: &inputEOF) else { break }
        }
        guard let data = buffer.floatChannelData else { return }
        let channels = Int(format.channelCount)
        let ptrs: [UnsafeMutablePointer<Float>] = (0..<channels).map { data[$0] }
        let got = ptrs.withUnsafeBufferPointer { bp -> Int32 in
            hr_dts_pull(decoder, bp.baseAddress!, Int32(channels), Int32(wanted))
        }
        buffer.frameLength = AVAudioFrameCount(max(0, got))
    }

    func seek(to frame: AVAudioFramePosition) throws {
        hr_dts_reset(decoder)
        inputEOF = false
        let target = max(0, frame)
        guard frameBytes > 0, frameSamples > 0 else {
            // No fixed frame size known: restart and decode forward.
            readOffset = 0
            try handle.seek(toOffset: dataStart)
            try skipDecoded(Int(target))
            return
        }
        // Start a few DTS frames early and throw that audio away: the decoder's synthesis filters need a little
        // history after a reset, or the first frames differ slightly from a straight decode.
        let frameIndex = max(0, Int(target / AVAudioFramePosition(frameSamples)) - DTSPCMSource.seekPreRollFrames)
        readOffset = min(dataSize, firstFrameOffset + UInt64(frameIndex) * frameBytes)
        try handle.seek(toOffset: dataStart + readOffset)
        try skipDecoded(Int(target) - frameIndex * frameSamples)
    }

    private func skipDecoded(_ frames: Int) throws {
        var remaining = frames
        while remaining > 0 {
            if hr_dts_available(decoder) == 0 {
                if inputEOF { return }
                guard Self.feed(handle: handle, decoder: decoder, dataSize: dataSize, offset: &readOffset, eof: &inputEOF) else { return }
                continue
            }
            remaining -= Int(hr_dts_skip(decoder, Int32(min(remaining, Int(Int32.max)))))
        }
    }

    /// Hands the next chunk of the data chunk to the decoder (or flushes it at the end). False once nothing is left.
    private static func feed(handle: FileHandle, decoder: OpaquePointer, dataSize: UInt64,
                             offset: inout UInt64, eof: inout Bool) -> Bool {
        if eof { return false }
        let left = dataSize - min(dataSize, offset)
        if left == 0 {
            hr_dts_push(decoder, nil, 0)
            eof = true
            return true
        }
        let chunk = handle.readData(ofLength: Int(min(left, UInt64(readChunk))))
        if chunk.isEmpty {
            hr_dts_push(decoder, nil, 0)
            eof = true
            return true
        }
        offset += UInt64(chunk.count)
        let ret = chunk.withUnsafeBytes { raw -> Int32 in
            hr_dts_push(decoder, raw.bindMemory(to: UInt8.self).baseAddress, Int32(chunk.count))
        }
        if ret < 0 { eof = true }
        return true
    }

    /// Offset and size of the "data" chunk of a RIFF/WAVE file.
    static func dataChunk(_ handle: FileHandle) throws -> (start: UInt64, size: UInt64) {
        try handle.seek(toOffset: 0)
        let riff = [UInt8](handle.readData(ofLength: 12))
        guard riff.count == 12, riff[0..<4] == [0x52, 0x49, 0x46, 0x46], riff[8..<12] == [0x57, 0x41, 0x56, 0x45] else {
            throw PCMSourceError.unsupportedFormat("RIFF")
        }
        let fileSize = try handle.seekToEnd()
        var pos: UInt64 = 12
        while pos + 8 <= fileSize {
            try handle.seek(toOffset: pos)
            let h = [UInt8](handle.readData(ofLength: 8))
            guard h.count == 8 else { break }
            let size = UInt64(h[4]) | UInt64(h[5]) << 8 | UInt64(h[6]) << 16 | UInt64(h[7]) << 24
            if h[0..<4] == [0x64, 0x61, 0x74, 0x61] {  // "data"
                // Some rippers write 0 or 0xFFFFFFFF for the size: use the rest of the file.
                let rest = fileSize - (pos + 8)
                return (pos + 8, (size == 0 || size > rest) ? rest : size)
            }
            pos += 8 + size + (size & 1)
        }
        throw PCMSourceError.unsupportedFormat("No data chunk")
    }

    /// Byte offsets of DTS core sync words (14/16-bit, either byte order) in `bytes`.
    static func syncOffsets(_ bytes: [UInt8], limit: Int) -> [Int] {
        let words: [[UInt8]] = [
            [0xFF, 0x1F, 0x00, 0xE8], [0xFE, 0x7F, 0x01, 0x80], [0x1F, 0xFF, 0xE8, 0x00], [0x7F, 0xFE, 0x80, 0x01],
        ]
        var found: [Int] = []
        var i = 0
        while i + 4 <= bytes.count && found.count < limit {
            if words.contains(where: { $0[0] == bytes[i] && $0[1] == bytes[i + 1] && $0[2] == bytes[i + 2] && $0[3] == bytes[i + 3] }) {
                found.append(i)
                i += 4
            } else {
                i += 1
            }
        }
        return found
    }

    /// WAV-order layouts for the channel counts DTS uses; other counts become discrete channels.
    static func layout(forChannels n: Int) -> AVAudioChannelLayout? {
        let tag: AudioChannelLayoutTag
        switch n {
        case 1: tag = kAudioChannelLayoutTag_Mono
        case 2: tag = kAudioChannelLayoutTag_Stereo
        case 5: tag = kAudioChannelLayoutTag_WAVE_5_0_B   // L R C Ls Rs
        case 6: tag = kAudioChannelLayoutTag_WAVE_5_1_B   // L R C LFE Ls Rs
        case 7: tag = kAudioChannelLayoutTag_WAVE_6_1     // L R C LFE Cs Ls Rs
        case 8: tag = kAudioChannelLayoutTag_WAVE_7_1     // L R C LFE Rls Rrs Ls Rs
        default: tag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(n)
        }
        return AVAudioChannelLayout(layoutTag: tag)
    }

    /// FFmpeg version of the bundled decoder, for About / diagnostics.
    static var ffmpegVersion: String { String(cString: hr_dts_ffmpeg_version()) }
}
