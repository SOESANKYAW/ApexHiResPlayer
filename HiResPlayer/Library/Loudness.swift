import Accelerate
import AVFoundation
import Foundation
import Observation
import SFBAudioEngine
import UIKit

// MARK: - Meter (EBU R128 / ITU-R BS.1770)

/// Measures the loudness of one stream of Float32, non-interleaved audio, fed in chunks.
///
/// - K-weighting: the two BS.1770 filters (a high shelf and a high-pass), worked out for the file's own sample
///   rate, so 44.1, 96 or 192 kHz files are measured as accurately as 48 kHz ones.
/// - 400 ms blocks every 100 ms (75 % overlap), each the weighted sum of the channels' mean squares
///   (surround channels count 1.41 times, LFE not at all; a mono file counts as played on both speakers).
/// - Gating: blocks below −70 LUFS, then blocks more than 10 LU below the rest, are left out.
/// - True peak: 4× oversampled below 96 kHz, 2× below 192 kHz, plain sample peak above.
final class LoudnessMeter {
    private let channels: Int
    private let weights: [Double]
    private var filters: [vDSP.Biquad<Double>]
    private let hop: Int
    private var hopFill = 0
    private var hopSum = 0.0
    private var recentHops: [Double] = []
    /// Mean square energy of each 400 ms block (already channel-weighted).
    private(set) var blocks: [Double] = []
    private var peakMeter: TruePeakMeter
    private var energy: [Double] = []
    private var squares: [Double] = []
    private var inputDouble: [Double] = []
    private var filteredDouble: [Double] = []

    init?(sampleRate: Double, channels: Int) {
        guard sampleRate > 0, channels > 0 else { return nil }
        self.channels = channels
        if channels == 1 {
            weights = [2]
        } else if channels >= 5 {
            // L R C LFE Ls Rs (WAVE / FLAC order), any extra channels at full weight.
            let layout: [Double] = [1, 1, 1, 0, 1.41, 1.41]
            weights = (0..<channels).map { layout[safe: $0] ?? 1 }
        } else {
            weights = Array(repeating: 1, count: channels)
        }
        let coefficients = LoudnessMeter.kWeighting(sampleRate: sampleRate)
        var made: [vDSP.Biquad<Double>] = []
        for _ in 0..<channels {
            guard let f = vDSP.Biquad(coefficients: coefficients, channelCount: 1, sectionCount: 2, ofType: Double.self)
            else { return nil }
            made.append(f)
        }
        filters = made
        hop = max(1, Int((sampleRate * 0.1).rounded()))
        peakMeter = TruePeakMeter(sampleRate: sampleRate, channels: channels)
    }

    /// The BS.1770 shelf and high-pass as two biquad sections, [b0, b1, b2, a1, a2] each, for any sample rate.
    /// At 48 kHz this gives the published values (shelf b0 1.53512485958697, high-pass a1 −1.99004745483398).
    static func kWeighting(sampleRate fs: Double) -> [Double] {
        var f0 = 1681.974450955533, q = 0.7071752369554196
        let gain = 3.999843853973347
        var k = tan(Double.pi * f0 / fs)
        let vh = pow(10, gain / 20)
        let vb = pow(vh, 0.4996667741545416)
        var a0 = 1 + k / q + k * k
        let shelf = [(vh + vb * k / q + k * k) / a0, 2 * (k * k - vh) / a0, (vh - vb * k / q + k * k) / a0,
                     2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0]
        f0 = 38.13547087602444
        q = 0.5003270373238773
        k = tan(Double.pi * f0 / fs)
        a0 = 1 + k / q + k * k
        let highPass = [1, -2, 1, 2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0]
        return shelf + highPass
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        let n = Int(buffer.frameLength)
        guard n > 0, let data = buffer.floatChannelData else { return }
        if energy.count < n {
            energy = [Double](repeating: 0, count: n)
            squares = [Double](repeating: 0, count: n)
            inputDouble = [Double](repeating: 0, count: n)
            filteredDouble = [Double](repeating: 0, count: n)
        }
        energy.withUnsafeMutableBufferPointer { e in vDSP_vclrD(e.baseAddress!, 1, vDSP_Length(n)) }
        for c in 0..<min(channels, Int(buffer.format.channelCount)) {
            let input = UnsafeBufferPointer(start: data[c], count: n)
            peakMeter.process(input, channel: c)
            var w = weights[c]
            guard w > 0 else { continue }
            inputDouble.withUnsafeMutableBufferPointer { dst in
                vDSP_vspdp(data[c], 1, dst.baseAddress!, 1, vDSP_Length(n))
            }
            filters[c].apply(input: inputDouble[0..<n], output: &filteredDouble[0..<n])
            filteredDouble.withUnsafeBufferPointer { f in
                squares.withUnsafeMutableBufferPointer { s in
                    energy.withUnsafeMutableBufferPointer { e in
                        vDSP_vsqD(f.baseAddress!, 1, s.baseAddress!, 1, vDSP_Length(n))
                        vDSP_vsmaD(s.baseAddress!, 1, &w, e.baseAddress!, 1, e.baseAddress!, 1, vDSP_Length(n))
                    }
                }
            }
        }
        // Cut into 100 ms steps; every step completes a 400 ms block with the three before it.
        energy.withUnsafeBufferPointer { e in
            var index = 0
            while index < n {
                let take = min(hop - hopFill, n - index)
                var sum = 0.0
                vDSP_sveD(e.baseAddress! + index, 1, &sum, vDSP_Length(take))
                hopSum += sum
                hopFill += take
                index += take
                if hopFill == hop {
                    recentHops.append(hopSum)
                    if recentHops.count > 4 { recentHops.removeFirst() }
                    if recentHops.count == 4 { blocks.append(recentHops.reduce(0, +) / Double(4 * hop)) }
                    hopSum = 0
                    hopFill = 0
                }
            }
        }
    }

    /// Integrated loudness in LUFS, or nil when the audio is shorter than one block or silent.
    var integrated: Double? { LoudnessMeter.integrated(blocks) }
    /// Highest true peak, linear (1 = full scale).
    var truePeak: Double { Double(peakMeter.peak) }

    static func loudness(_ meanSquare: Double) -> Double { -0.691 + 10 * log10(meanSquare) }

    static func integrated(_ blocks: [Double]) -> Double? {
        let absoluteGate = pow(10, (-70 + 0.691) / 10)
        let loud = blocks.filter { $0 > absoluteGate }
        guard !loud.isEmpty else { return nil }
        let relative = loudness(loud.reduce(0, +) / Double(loud.count)) - 10
        let relativeGate = pow(10, (relative + 0.691) / 10)
        let kept = loud.filter { $0 > relativeGate }
        guard !kept.isEmpty else { return nil }
        return loudness(kept.reduce(0, +) / Double(kept.count))
    }
}

/// Peak between the samples: the audio is upsampled with a 49-tap (4×) or 25-tap (2×) windowed-sinc filter,
/// as a DAC would reconstruct it, and the highest value is kept.
private struct TruePeakMeter {
    private let phases: [[Float]]
    private let historyLength: Int
    private var history: [[Float]]
    private var work: [Float] = []
    private var output: [Float] = []
    private(set) var peak: Float = 0

    init(sampleRate: Double, channels: Int) {
        let factor = sampleRate < 96_000 ? 4 : (sampleRate < 192_000 ? 2 : 1)
        if factor == 1 {
            phases = []
        } else {
            let n = factor * 12 + 1
            let centre = Double(n - 1) / 2
            let taps: [Double] = (0..<n).map { i in
                let m = Double(i) - centre
                let x = m / Double(factor)
                let sinc = x == 0 ? 1 : sin(Double.pi * x) / (Double.pi * x)
                return sinc * (0.5 + 0.5 * cos(Double.pi * m / (Double(n + 1) / 2)))
            }
            // Each phase is one fractional position; reversed so vDSP_conv (a correlation) convolves.
            phases = (0..<factor).map { p in
                Array(stride(from: p, to: n, by: factor).map { Float(taps[$0]) }.reversed())
            }
        }
        historyLength = max(0, (phases.map(\.count).max() ?? 1) - 1)
        history = Array(repeating: [Float](repeating: 0, count: historyLength), count: channels)
    }

    mutating func process(_ input: UnsafeBufferPointer<Float>, channel c: Int) {
        guard let base = input.baseAddress, !input.isEmpty else { return }
        var samplePeak: Float = 0
        vDSP_maxmgv(base, 1, &samplePeak, vDSP_Length(input.count))
        peak = max(peak, samplePeak)
        guard !phases.isEmpty else { return }
        // The end of the previous chunk, then this chunk, in buffers kept between calls (no allocation per chunk).
        let keep = historyLength
        let total = keep + input.count
        if work.count < total {
            work = [Float](repeating: 0, count: total)
            output = [Float](repeating: 0, count: total)
        }
        work.replaceSubrange(0..<keep, with: history[c])
        work.withUnsafeMutableBufferPointer { w in
            (w.baseAddress! + keep).update(from: base, count: input.count)
        }
        for phase in phases {
            let count = total - phase.count + 1
            guard count > 0 else { continue }
            var high: Float = 0
            work.withUnsafeBufferPointer { xs in
                phase.withUnsafeBufferPointer { f in
                    output.withUnsafeMutableBufferPointer { o in
                        vDSP_conv(xs.baseAddress!, 1, f.baseAddress!, 1, o.baseAddress!, 1,
                                  vDSP_Length(count), vDSP_Length(f.count))
                        vDSP_maxmgv(o.baseAddress!, 1, &high, vDSP_Length(count))
                    }
                }
            }
            peak = max(peak, high)
        }
        history[c].replaceSubrange(0..<keep, with: work[(total - keep)..<total])
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: - Results kept in the app

/// What the scan measured for one song. ReplayGain 2.0 aims at −18 LUFS, so the gain is −18 minus the loudness.
struct LoudnessEntry: Codable, Equatable {
    /// The song file's date when measured; a changed file is measured again.
    var modified: Date
    var lufs: Double
    /// True peak, linear.
    var peak: Double
    var albumLUFS: Double?
    var albumPeak: Double?
    /// DSD to PCM Gain used for the measurement. Nil for other files, and for DSD measured before build 17.
    var dsdGainDB: Double?

    /// The same measurement as it would be with another DSD to PCM Gain: everything moves by the difference.
    /// Nil when the gain it was measured with isn't known.
    func adjusted(toDSDGainDB gain: Double) -> LoudnessEntry? {
        guard let measured = dsdGainDB else { return nil }
        let shift = gain - measured
        guard shift != 0 else { return self }
        let factor = pow(10, shift / 20)
        var e = self
        e.lufs += shift
        e.peak *= factor
        e.albumLUFS = albumLUFS.map { $0 + shift }
        e.albumPeak = albumPeak.map { $0 * factor }
        e.dsdGainDB = gain
        return e
    }

    /// The loudest true peak that matters for the DSD level, as it would be at 0 dB gain: the album's when it was
    /// measured, else the song's. Nil when the gain it was measured with isn't known.
    var dsdPeakAtZeroGain: Double? { adjusted(toDSDGainDB: 0).map { $0.albumPeak ?? $0.peak } }

    /// The Auto choice for DSD to PCM Gain: as loud as possible with the peak at or below -1 dBTP, at most +6 dB
    /// (the usual CD-like level). Rounded down to 0.1 dB.
    static func autoDSDGainDB(peakAtZeroGain peak: Double) -> Double {
        guard peak > 0 else { return 6 }
        return min(6, ((-1 - 20 * log10(peak)) * 10).rounded(.down) / 10)
    }

    static let reference = -18.0
    var trackGain: Double { LoudnessEntry.reference - lufs }
    var albumGain: Double? { albumLUFS.map { LoudnessEntry.reference - $0 } }
}

/// Scan results, in Application Support/loudness.json by song path. The music files are never written to.
@Observable
final class LoudnessStore {
    static let shared = LoudnessStore()

    private(set) var entries: [String: LoudnessEntry] = [:]
    @ObservationIgnored private let saveQueue = DispatchQueue(label: "loudness.save", qos: .utility)

    private static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("loudness.json")
    }

    init() {
        if let data = try? Data(contentsOf: LoudnessStore.fileURL),
           let saved = try? JSONDecoder().decode([String: LoudnessEntry].self, from: data) {
            entries = saved
        }
    }

    /// The measurement for this song, if it was made on the file as it is now. DSD is given for `dsdGainDB`, or for
    /// the DSD to PCM Gain setting when that is nil; without a known gain it counts as not measured.
    func entry(for track: Track, dsdGainDB: Double? = nil) -> LoudnessEntry? {
        guard let e = entries[track.relativePath], abs(e.modified.timeIntervalSince(track.modified)) < 1 else { return nil }
        guard track.isDSD else { return e }
        let settings = AppSettings.shared
        let gain = dsdGainDB
            ?? (settings.dsdAutoGain ? e.dsdPeakAtZeroGain.map(LoudnessEntry.autoDSDGainDB) : settings.dsdGainDB)
        return gain.flatMap { e.adjusted(toDSDGainDB: $0) }
    }

    /// The Auto gain for `track`, played with the other songs of its album in `album`. One level for all of them, so
    /// the balance between songs stays as mastered. Nil until every one is measured (`skipping`: can't be measured).
    func autoDSDGainDB(for track: Track, album: [Track], skipping: (Track) -> Bool = { _ in false }) -> Double? {
        if let own = entry(for: track, dsdGainDB: 0), let albumPeak = own.albumPeak {
            return LoudnessEntry.autoDSDGainDB(peakAtZeroGain: albumPeak)
        }
        var loudest: Double?
        for song in album where !skipping(song) {
            guard let e = entry(for: song, dsdGainDB: 0) else { return nil }
            loudest = max(loudest ?? 0, e.peak)
        }
        return loudest.map(LoudnessEntry.autoDSDGainDB)
    }

    func store(_ new: [String: LoudnessEntry]) {
        entries.merge(new) { _, latest in latest }
        save()
    }

    func clear() {
        entries = [:]
        save()
    }

    private func save() {
        let copy = entries
        saveQueue.async {
            if let data = try? JSONEncoder().encode(copy) {
                SafeAtomicWriter.write(data, to: LoudnessStore.fileURL, label: "loudness measurements", allowEmpty: true)
            }
        }
    }
}

/// Only mutated on the main thread; saving hands a copy to a background queue.
extension LoudnessStore: @unchecked Sendable {}

/// ReplayGain values for playback: the file's own tags first, the scan for whatever the tags leave out.
struct LevelValues {
    var trackGain: Double?
    var trackPeak: Double?
    var albumGain: Double?
    var albumPeak: Double?

    /// `dsdGainDB`: the gain a DSD song is converted with (nil: the setting's own choice).
    init(_ track: Track, dsdGainDB: Double? = nil) {
        let scan = LoudnessStore.shared.entry(for: track, dsdGainDB: dsdGainDB)
        let tagged = track.rgTrackGain != nil || track.rgAlbumGain != nil
        // Gains come from the tags alone when there are any, so tagged and measured values never mix.
        trackGain = tagged ? track.rgTrackGain : scan?.trackGain
        albumGain = tagged ? track.rgAlbumGain : scan?.albumGain
        trackPeak = track.rgTrackPeak ?? scan?.peak
        albumPeak = track.rgAlbumPeak ?? (tagged ? nil : scan?.albumPeak)
    }
}

// MARK: - Measuring files

enum LoudnessAnalyzer {
    /// Decodes the whole song (or the CUE track's slice) and measures it. Nil for silence or anything that can't be
    /// decoded. DSD files are decoded via `DSDPCMSource` at `dsdGainDB`; DTS-in-WAV via `DTSPCMSource`, folded to
    /// stereo as most outputs play it.
    static func measure(_ track: Track, dsdGainDB: Double = 6.0, isCancelled: () -> Bool) -> (meter: LoudnessMeter, lufs: Double)? {
        var source: PCMSource?
        if CompressedWAVCheck.isDTS(track.url) {
            guard let dts = try? DTSPCMSource(url: track.url) else { return nil }
            source = dts.format.channelCount > 2 ? (try? StereoDownmixSource(inner: dts)) : dts
        } else if track.isDSD {
            source = try? DSDPCMSource(url: track.url, targetRate: 88_200, gainDB: dsdGainDB)
        } else if let decoder = try? AudioDecoder(url: track.url) {
            source = try? DecoderPCMSource(decoder: decoder)
        }
        guard var activeSource = source else { return nil }
        if let start = track.cueStart {
            guard let region = try? RegionSource(inner: activeSource, start: start, end: track.cueEnd) else { return nil }
            activeSource = region
        }
        guard let meter = LoudnessMeter(sampleRate: activeSource.format.sampleRate, channels: Int(activeSource.format.channelCount)),
              let buffer = AVAudioPCMBuffer(pcmFormat: activeSource.format, frameCapacity: 32_768) else { return nil }
        while !isCancelled() {
            guard (try? activeSource.read(into: buffer)) != nil, buffer.frameLength > 0 else { break }
            meter.process(buffer)
        }
        guard !isCancelled(), let lufs = meter.integrated else { return nil }
        return (meter, lufs)
    }

    /// Measures generated test tones from EBU Tech 3341 and reports each next to the expected value,
    /// so the meter can be checked on the phone itself.
    static func selfTest() -> [(name: String, measured: String, passed: Bool)] {
        var out: [(name: String, measured: String, passed: Bool)] = []
        func tones(_ rate: Double, _ parts: [(dbfs: Double, seconds: Double)], frequency: Double = 1000,
                   phase: Double = 0) -> LoudnessMeter? {
            guard let meter = LoudnessMeter(sampleRate: rate, channels: 2),
                  let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else { return nil }
            var t = 0
            for part in parts {
                let amplitude = Float(pow(10, part.dbfs / 20))
                var left = Int(part.seconds * rate)
                while left > 0 {
                    let n = min(left, 32_768)
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
                          let data = buffer.floatChannelData else { return nil }
                    for i in 0..<n {
                        let v = amplitude * Float(sin(2 * Double.pi * frequency * Double(t + i) / rate + phase))
                        data[0][i] = v
                        data[1][i] = v
                    }
                    buffer.frameLength = AVAudioFrameCount(n)
                    meter.process(buffer)
                    t += n
                    left -= n
                }
            }
            return meter
        }
        for rate in [44_100.0, 48_000, 96_000] {
            let lufs = tones(rate, [(-23, 20)])?.integrated
            out.append(("1 kHz at −23 dBFS, \(rate.truncatingRemainder(dividingBy: 1000) == 0 ? String(Int(rate / 1000)) : String(format: "%.1f", rate / 1000)) kHz (expect −23.0 ±0.1)",
                         lufs.map { String(format: "%.2f LUFS", $0) } ?? "no result",
                         lufs.map { abs($0 + 23) <= 0.1 } ?? false))
        }
        let low384 = tones(384_000, [(-23, 4)], frequency: 60)?.integrated
        out.append(("60 Hz at −23 dBFS, 384 kHz (expect −26.63 ±0.1)",
                     low384.map { String(format: "%.2f LUFS", $0) } ?? "no result",
                     low384.map { abs($0 + 26.63) <= 0.1 } ?? false))
        let gated = tones(48_000, [(-72, 10), (-36, 10), (-23, 60), (-36, 10), (-72, 10)])?.integrated
        out.append(("Quiet parts left out, Tech 3341 case 4 (expect −23.0 ±0.1)",
                     gated.map { String(format: "%.2f LUFS", $0) } ?? "no result",
                     gated.map { abs($0 + 23) <= 0.1 } ?? false))
        // 12 kHz at 48 kHz, 45° phase: every sample is at −3 dB, the wave itself reaches 0 dB between them.
        let peak = tones(48_000, [(0, 1)], frequency: 12_000, phase: Double.pi / 4)?.truePeak
        let peakDB = peak.map { 20 * log10($0) }
        out.append(("Peak between samples (expect 0.0 dBTP, +0.2/−0.4)",
                     peakDB.map { String(format: "%+.2f dBTP", $0) } ?? "no result",
                     peakDB.map { $0 <= 0.2 && $0 >= -0.4 } ?? false))
        return out
    }
}

// MARK: - Scanning the library

/// Scans albums one after another in the background and keeps the results. Runs while the app is open
/// (and for a short while after it goes to the background, or as long as music is playing).
@Observable
final class LoudnessScanner {
    static let shared = LoudnessScanner()

    private(set) var isRunning = false
    private(set) var done = 0
    private(set) var total = 0
    private(set) var current = ""
    private(set) var lastMessage: String?
    @ObservationIgnored var onTrackMeasured: ((String) -> Void)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var backgroundID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var onDemandQueue: [Track] = []
    @ObservationIgnored private var onDemandQueued: Set<String> = []
    @ObservationIgnored private var onDemandFailed: Set<String> = []
    @ObservationIgnored private var onDemandTask: Task<Void, Never>?

    /// Songs the scan would measure: unless `all`, only those without ReplayGain tags or a scan result.
    static func songsToScan(in albums: [Album], all: Bool) -> [[Track]] {
        albums.compactMap { album in
            let usable = album.tracks
            guard !usable.isEmpty else { return nil }
            if all { return usable }
            let needed = usable.contains { $0.rgTrackGain == nil && $0.rgAlbumGain == nil
                && LoudnessStore.shared.entry(for: $0) == nil }
            // The whole album is measured, so its album value covers every song in it.
            return needed ? usable : nil
        }
    }

    func start(albums: [Album], all: Bool) {
        guard !isRunning else { return }
        onDemandTask?.cancel()
        onDemandTask = nil
        onDemandQueue.removeAll()
        onDemandQueued.removeAll()
        onDemandFailed.removeAll()
        let groups = LoudnessScanner.songsToScan(in: albums, all: all)
        total = groups.reduce(0) { $0 + $1.count }
        done = 0
        lastMessage = nil
        guard total > 0 else {
            lastMessage = "Nothing to scan: every song already has ReplayGain tags or a scan result."
            return
        }
        isRunning = true
        let dsdGain = AppSettings.shared.dsdGainDB
        // One shared scanner for the whole app, so it is held strongly (it never goes away).
        let scanner = self
        backgroundID = UIApplication.shared.beginBackgroundTask(withName: "Loudness scan") {
            scanner.endBackground()
        }
        task = Task.detached(priority: .utility) {
            var measured = 0, skipped = 0
            for group in groups {
                if Task.isCancelled { break }
                var results: [String: LoudnessEntry] = [:]
                var albumBlocks: [Double] = []
                var albumPeak = 0.0
                for track in group {
                    if Task.isCancelled { break }
                    let name = track.displayTitle
                    await MainActor.run { scanner.current = name }
                    if let result = LoudnessAnalyzer.measure(track, dsdGainDB: dsdGain, isCancelled: { Task.isCancelled }) {
                        let meter = result.meter
                        results[track.relativePath] = LoudnessEntry(modified: track.modified, lufs: result.lufs,
                                                                    peak: meter.truePeak,
                                                                    dsdGainDB: track.isDSD ? dsdGain : nil)
                        albumBlocks += meter.blocks
                        albumPeak = max(albumPeak, meter.truePeak)
                        measured += 1
                    } else if !Task.isCancelled {
                        skipped += 1
                    }
                    await MainActor.run { scanner.done += 1 }
                }
                if Task.isCancelled { break }
                // Album values only for a real album, not a pile of songs with no album name.
                let hasAlbum = !(group.first?.album ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                if hasAlbum, let albumLUFS = LoudnessMeter.integrated(albumBlocks) {
                    for key in results.keys {
                        results[key]?.albumLUFS = albumLUFS
                        results[key]?.albumPeak = albumPeak
                    }
                }
                let finished = results
                await MainActor.run { LoudnessStore.shared.store(finished) }
            }
            let cancelled = Task.isCancelled
            let measuredCount = measured, skippedCount = skipped
            await MainActor.run {
                scanner.isRunning = false
                scanner.current = ""
                var text = cancelled ? "Stopped. " : ""
                text += "Measured \(measuredCount) song\(measuredCount == 1 ? "" : "s")"
                if skippedCount > 0 { text += ", \(skippedCount) couldn't be read" }
                scanner.lastMessage = text + "."
                scanner.endBackground()
            }
        }
    }

    func cancel() {
        task?.cancel()
    }

    private func endBackground() {
        if backgroundID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundID)
            backgroundID = .invalid
        }
    }

    /// Queues individual tracks (e.g. playing or upcoming) for background true-peak + LUFS measurement
    /// without starting a full library scan. Coalesces duplicates and pauses during manual scans.
    @MainActor
    func measureOnDemand(_ tracks: [Track]) {
        guard !isRunning else { return }
        for track in tracks {
            let path = track.relativePath
            guard LoudnessStore.shared.entry(for: track) == nil,
                  !onDemandQueued.contains(path),
                  !onDemandFailed.contains(path) else { continue }
            onDemandQueue.append(track)
            onDemandQueued.insert(path)
        }
        if onDemandTask == nil && !onDemandQueue.isEmpty {
            runNextOnDemand()
        }
    }

    /// Tried in the background and failed (silence, or a file that can't be decoded).
    func couldNotMeasure(_ track: Track) -> Bool { onDemandFailed.contains(track.relativePath) }

    @MainActor
    private func runNextOnDemand() {
        guard !isRunning, !onDemandQueue.isEmpty else {
            onDemandTask = nil
            return
        }
        let track = onDemandQueue.removeFirst()
        let dsdGain = AppSettings.shared.dsdGainDB
        let scanner = self
        onDemandTask = Task.detached(priority: .utility) {
            let measured = LoudnessAnalyzer.measure(track, dsdGainDB: dsdGain, isCancelled: { Task.isCancelled })
            // Plain values only cross to the main actor (the meter itself is not Sendable).
            let result = measured.map { (lufs: $0.lufs, peak: $0.meter.truePeak) }
            await MainActor.run {
                scanner.onDemandQueued.remove(track.relativePath)
                guard !Task.isCancelled else {
                    scanner.onDemandTask = nil
                    return
                }
                if let result {
                    let entry = LoudnessEntry(modified: track.modified, lufs: result.lufs, peak: result.peak,
                                              dsdGainDB: track.isDSD ? dsdGain : nil)
                    LoudnessStore.shared.store([track.relativePath: entry])
                    scanner.onTrackMeasured?(track.relativePath)
                } else {
                    scanner.onDemandFailed.insert(track.relativePath)
                }
                scanner.onDemandTask = nil
                scanner.runNextOnDemand()
            }
        }
    }
}

extension LoudnessScanner: @unchecked Sendable {}
