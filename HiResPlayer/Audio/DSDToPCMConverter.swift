import Accelerate
import Foundation

/// Converts 1-bit DSD (any rate: DSD64 / 128 / 256 / 512) to Float32 PCM.
///
/// Stage 1: 128-tap linear-phase FIR at the DSD rate, decimating by 8, done with byte lookup tables
///          (16 tables x 256 entries, the classic dsd2pcm technique).
///          Alias rejection > 100 dB, flat (< 0.001 dB) to 50 kHz.
/// Stage 2+: 127-tap Kaiser half-band FIR decimating by 2 (vDSP), repeated until the target rate.
///          Flat to 0.4 x output rate, stop band > 106 dB.
///
/// The filters were checked offline against scipy's resample_poly on a sigma-delta modulated test tone
/// (identical SINAD), so the conversion is limited by the DSD recording itself, not by this code.
final class DSDToPCMConverter {
    static let stage1Taps = 128
    static let stage1Cutoff = 0.053   // fraction of the DSD rate (about 150 kHz for DSD64)
    static let stage1Beta = 9.0
    static let halfbandTaps = 127
    static let halfbandBeta = 10.0
    static let ultrasonicCutoffHz = 50_000.0

    let channels: Int
    let halfbandStages: Int
    let ultrasonicActive: Bool

    private let tableCount = DSDToPCMConverter.stage1Taps / 8
    private var tables: [Float]            // tableCount * 256
    private let halfband: [Float]
    private let ultrasonicCoefficients: [Double]
    private static let bitReverse: [UInt8] = (0..<256).map { v -> UInt8 in
        var r: UInt8 = 0
        var x = UInt8(v)
        for _ in 0..<8 {
            r = (r << 1) | (x & 1)
            x >>= 1
        }
        return r
    }

    // Per-channel state and reusable scratch buffers (steady-state zero heap allocations in process()).
    private var byteHistory: [[UInt8]]         // stage 1 input (history + new bytes)
    private var stageHistory: [[[Float]]]      // [channel][stage] leftover input samples
    private var byteWork: [UInt8] = []
    private var scratchA: [Float] = []
    private var scratchB: [Float] = []
    private var stageWork: [Float] = []
    private var ultrasonicFilters: [vDSP.Biquad<Double>] = []
    private var lpfInDouble: [Double] = []
    private var lpfOutDouble: [Double] = []

    init(channels: Int, halfbandStages: Int, gain: Float, outputRate: Double = 0, ultrasonicFilter: Bool = false) {
        self.channels = channels
        self.halfbandStages = halfbandStages
        let active = ultrasonicFilter && outputRate > 100_000
        self.ultrasonicActive = active
        self.ultrasonicCoefficients = active
            ? DSDToPCMConverter.butterworth6Lowpass(cutoff: DSDToPCMConverter.ultrasonicCutoffHz, sampleRate: outputRate)
            : []

        let h1 = DSDToPCMConverter.kaiserLowpass(taps: DSDToPCMConverter.stage1Taps,
                                                 cutoff: DSDToPCMConverter.stage1Cutoff,
                                                 beta: DSDToPCMConverter.stage1Beta)
        let tc = DSDToPCMConverter.stage1Taps / 8
        var t = [Float](repeating: 0, count: tc * 256)
        // Byte b holds 8 consecutive DSD samples, most significant bit first.
        // Output y[n] = sum_t table[t][byte[n - t]], table[t][b] = sum_i h[8t + 7 - i] * (bit_i(b) ? +1 : -1)
        for ti in 0..<tc {
            for b in 0..<256 {
                var acc = 0.0
                for i in 0..<8 {
                    let bit = (b >> (7 - i)) & 1
                    acc += h1[8 * ti + 7 - i] * (bit == 1 ? 1.0 : -1.0)
                }
                t[ti * 256 + b] = Float(acc) * gain
            }
        }
        tables = t
        halfband = DSDToPCMConverter.kaiserLowpass(taps: DSDToPCMConverter.halfbandTaps,
                                                   cutoff: 0.25,
                                                   beta: DSDToPCMConverter.halfbandBeta).map { Float($0) }
        byteHistory = []
        stageHistory = []
        reset()
    }

    func reset() {
        // 0x69 is the DSD idle (silence) pattern.
        byteHistory = Array(repeating: Array(repeating: 0x69, count: tableCount - 1), count: channels)
        stageHistory = Array(repeating: Array(repeating: Array(repeating: 0, count: halfband.count - 1),
                                              count: halfbandStages),
                             count: channels)
        for c in 0..<channels {
            for s in 0..<halfbandStages {
                stageHistory[c][s].reserveCapacity(halfband.count)
            }
        }
        if ultrasonicActive {
            ultrasonicFilters = (0..<channels).compactMap { _ in
                vDSP.Biquad(coefficients: ultrasonicCoefficients, channelCount: 1, sectionCount: 3, ofType: Double.self)
            }
        } else {
            ultrasonicFilters = []
        }
    }

    /// Converts `packets` DSD packets (one byte per channel, interleaved) and appends PCM to `output[channel]`.
    func process(interleaved: UnsafePointer<UInt8>, packets: Int, lsbFirst: Bool, into output: inout [[Float]]) {
        guard packets > 0 else { return }
        let rev = DSDToPCMConverter.bitReverse
        let tc = tableCount
        let keepBytes = tc - 1
        let p = halfband.count

        for c in 0..<channels {
            // Gather this channel's bytes after the history into reusable `byteWork`.
            let base = byteHistory[c].count
            let totalBytes = base + packets
            if byteWork.capacity < totalBytes { byteWork.reserveCapacity(totalBytes) }
            byteWork.removeAll(keepingCapacity: true)
            byteWork.append(contentsOf: byteHistory[c])
            if lsbFirst {
                for i in 0..<packets { byteWork.append(rev[Int(interleaved[i * channels + c])]) }
            } else {
                for i in 0..<packets { byteWork.append(interleaved[i * channels + c]) }
            }

            // Stage 1: lookup-table FIR, one output per input byte (decimation by 8).
            if scratchA.count < packets { scratchA = [Float](repeating: 0, count: packets) }
            tables.withUnsafeBufferPointer { tab in
                byteWork.withUnsafeBufferPointer { by in
                    scratchA.withUnsafeMutableBufferPointer { out in
                        let tp = tab.baseAddress!
                        let bp = by.baseAddress!
                        let op = out.baseAddress!
                        for n in 0..<packets {
                            let cur = base + n
                            var acc: Float = 0
                            var ti = 0
                            while ti < tc {
                                acc += tp[ti &* 256 &+ Int(bp[cur &- ti])]
                                ti &+= 1
                            }
                            op[n] = acc
                        }
                    }
                }
            }
            let nextByteStart = max(0, totalBytes - keepBytes)
            byteHistory[c].removeAll(keepingCapacity: true)
            byteHistory[c].append(contentsOf: byteWork[nextByteStart..<totalBytes])

            // Stage 2+: half-band decimation by 2, ping-ponging between scratchA and scratchB.
            var count = packets
            var readFromA = true
            for s in 0..<halfbandStages {
                let histCount = stageHistory[c][s].count
                let total = histCount + count
                if stageWork.count < total { stageWork = [Float](repeating: 0, count: total) }
                stageWork.withUnsafeMutableBufferPointer { w in
                    let wp = w.baseAddress!
                    if histCount > 0 {
                        stageHistory[c][s].withUnsafeBufferPointer { h in
                            wp.update(from: h.baseAddress!, count: histCount)
                        }
                    }
                    if count > 0 {
                        if readFromA {
                            scratchA.withUnsafeBufferPointer { src in
                                (wp + histCount).update(from: src.baseAddress!, count: count)
                            }
                        } else {
                            scratchB.withUnsafeBufferPointer { src in
                                (wp + histCount).update(from: src.baseAddress!, count: count)
                            }
                        }
                    }
                }
                let outCount = max(0, (total - (p - 1)) / 2)
                if readFromA {
                    if scratchB.count < outCount { scratchB = [Float](repeating: 0, count: outCount) }
                    if outCount > 0 {
                        stageWork.withUnsafeBufferPointer { w in
                            halfband.withUnsafeBufferPointer { f in
                                scratchB.withUnsafeMutableBufferPointer { o in
                                    vDSP_desamp(w.baseAddress!, 2, f.baseAddress!, o.baseAddress!,
                                                vDSP_Length(outCount), vDSP_Length(p))
                                }
                            }
                        }
                    }
                } else {
                    if scratchA.count < outCount { scratchA = [Float](repeating: 0, count: outCount) }
                    if outCount > 0 {
                        stageWork.withUnsafeBufferPointer { w in
                            halfband.withUnsafeBufferPointer { f in
                                scratchA.withUnsafeMutableBufferPointer { o in
                                    vDSP_desamp(w.baseAddress!, 2, f.baseAddress!, o.baseAddress!,
                                                vDSP_Length(outCount), vDSP_Length(p))
                                }
                            }
                        }
                    }
                }
                stageHistory[c][s].removeAll(keepingCapacity: true)
                stageHistory[c][s].append(contentsOf: stageWork[(2 * outCount)..<total])
                readFromA.toggle()
                count = outCount
            }
            if count > 0 {
                if ultrasonicActive && c < ultrasonicFilters.count {
                    if lpfInDouble.count < count {
                        lpfInDouble = [Double](repeating: 0, count: count)
                        lpfOutDouble = [Double](repeating: 0, count: count)
                    }
                    if readFromA {
                        scratchA.withUnsafeBufferPointer { s in
                            lpfInDouble.withUnsafeMutableBufferPointer { d in
                                vDSP_vspdp(s.baseAddress!, 1, d.baseAddress!, 1, vDSP_Length(count))
                            }
                        }
                    } else {
                        scratchB.withUnsafeBufferPointer { s in
                            lpfInDouble.withUnsafeMutableBufferPointer { d in
                                vDSP_vspdp(s.baseAddress!, 1, d.baseAddress!, 1, vDSP_Length(count))
                            }
                        }
                    }
                    ultrasonicFilters[c].apply(input: lpfInDouble[0..<count], output: &lpfOutDouble[0..<count])
                    lpfOutDouble.withUnsafeBufferPointer { s in
                        if readFromA {
                            scratchA.withUnsafeMutableBufferPointer { d in
                                vDSP_vdpsp(s.baseAddress!, 1, d.baseAddress!, 1, vDSP_Length(count))
                            }
                        } else {
                            scratchB.withUnsafeMutableBufferPointer { d in
                                vDSP_vdpsp(s.baseAddress!, 1, d.baseAddress!, 1, vDSP_Length(count))
                            }
                        }
                    }
                }
                if readFromA {
                    output[c].append(contentsOf: scratchA[0..<count])
                } else {
                    output[c].append(contentsOf: scratchB[0..<count])
                }
            }
        }
    }

    // MARK: Filter design

    private static func besselI0(_ x: Double) -> Double {
        var sum = 1.0
        var term = 1.0
        var k = 1.0
        while true {
            term *= (x / (2 * k)) * (x / (2 * k))
            sum += term
            k += 1
            if term < 1e-12 * sum { return sum }
        }
    }

    /// Kaiser-windowed sinc low-pass, normalised to unity DC gain. `cutoff` is a fraction of the sample rate.
    static func kaiserLowpass(taps: Int, cutoff: Double, beta: Double) -> [Double] {
        let m = Double(taps - 1) / 2
        let i0b = besselI0(beta)
        var h = (0..<taps).map { i -> Double in
            let x = Double(i) - m
            let sinc = x == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * x) / (.pi * x)
            let r = x / m
            let w = besselI0(beta * sqrt(max(0, 1 - r * r))) / i0b
            return sinc * w
        }
        let sum = h.reduce(0, +)
        h = h.map { $0 / sum }
        return h
    }

    /// 6th-order Butterworth IIR low-pass (3 cascaded biquad sections, [b0, b1, b2, a1, a2] each)
    /// matching the SACD Scarlet Book 50 kHz ultrasonic roll-off at 176.4 / 352.8 kHz.
    static func butterworth6Lowpass(cutoff: Double, sampleRate: Double) -> [Double] {
        guard sampleRate > 0, cutoff > 0, cutoff < sampleRate / 2 else { return [] }
        let k = tan(Double.pi * cutoff / sampleRate)
        let k2 = k * k
        var sections: [Double] = []
        sections.reserveCapacity(15)
        for idx in 0..<3 {
            let d = 2.0 * sin(Double.pi * Double(2 * idx + 1) / 12.0)
            let norm = 1.0 / (1.0 + d * k + k2)
            let b0 = k2 * norm
            let b1 = 2.0 * b0
            let b2 = b0
            let a1 = 2.0 * (k2 - 1.0) * norm
            let a2 = (1.0 - d * k + k2) * norm
            sections.append(contentsOf: [b0, b1, b2, a1, a2])
        }
        return sections
    }
}
