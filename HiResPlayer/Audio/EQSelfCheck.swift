import Accelerate
import AVFoundation

extension EQFilter.Kind {
    var avType: AVAudioUnitEQFilterType {
        switch self {
        case .peak: return .parametric
        case .lowShelf: return .lowShelf
        case .highShelf: return .highShelf
        }
    }
}

extension AVAudioUnitEQ {
    /// Puts `filters` in the first bands and bypasses the rest. Values stay inside Apple's ranges:
    /// gain -96 to +24 dB, bandwidth 0.05 to 5 octaves, frequency 20 Hz to just under half the sample rate.
    /// Apple's shelf filters have no Q setting, so a shelf's Q is not used.
    func setFilters(_ filters: [EQFilter], preampDB: Float, mapping: BandwidthMapping, sampleRate: Double) {
        globalGain = max(-96, min(24, preampDB))
        let top = Float(sampleRate / 2) * 0.98
        for (i, band) in bands.enumerated() {
            guard i < filters.count else {
                band.bypass = true
                continue
            }
            let f = filters[i]
            let frequency = max(20, min(f.frequency, top))
            band.filterType = f.kind.avType
            band.frequency = frequency
            band.gain = max(-96, min(24, f.gain))
            band.bandwidth = EQMath.octaves(fromQ: f.q, frequency: frequency, sampleRate: sampleRate, mapping: mapping)
            band.bypass = false
        }
    }
}

/// Measures what Apple's EQ unit really does with a profile. It plays a single click through the EQ offline
/// (nothing is heard), takes the spectrum of what comes out, and compares it with the curve the profile
/// describes, so a conversion error shows up as a number.
enum EQSelfCheck {
    struct Report {
        /// Largest difference between the measured and the intended curve, 20 Hz to 20 kHz, in dB.
        var maxErrorDB: Double
        /// The same for the peak filters alone, with each Q → octaves mapping.
        var peakErrorDB: [BandwidthMapping: Double]
        /// The mapping that matched Apple's EQ best (it is used from now on).
        var bestMapping: BandwidthMapping
        /// The filter that matched worst on its own, and by how much.
        var worstFilter: EQFilter?
        var worstFilterErrorDB: Double
    }

    enum CheckError: LocalizedError {
        case setup, render
        var errorDescription: String? {
            switch self {
            case .setup: return "Couldn't set up the offline EQ check."
            case .render: return "The offline EQ check failed while rendering."
            }
        }
    }

    static let sampleRate = 48_000.0
    /// Impulse response length: 1.4 s at 48 kHz, long enough for narrow low-frequency filters to ring out.
    static let length = 65_536

    static func run(filters: [EQFilter], current: BandwidthMapping) throws -> Report {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            throw CheckError.setup
        }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let eq = AVAudioUnitEQ(numberOfBands: PlaybackEngine.eqBandCount)
        engine.attach(player)
        engine.attach(eq)
        engine.connect(player, to: eq, format: format)
        engine.connect(eq, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        defer {
            player.stop()
            engine.stop()
        }

        func measure(_ set: [EQFilter], mapping: BandwidthMapping) throws -> [Double] {
            eq.setFilters(set, preampDB: 0, mapping: mapping, sampleRate: sampleRate)
            eq.bypass = set.isEmpty
            let ir = try impulseResponse(engine: engine, player: player, eq: eq, format: format)
            return try spectrumDB(ir)
        }

        // The path with the EQ bypassed: takes any level change in the mixer out of the comparison.
        let reference = try measure([], mapping: current)
        func deviation(_ measured: [Double], _ set: [EQFilter]) -> Double {
            var worst = 0.0
            for (i, f) in EQMath.checkFrequencies.enumerated() {
                let intended = set.reduce(0.0) { $0 + EQMath.responseDB($1, at: f, sampleRate: sampleRate) }
                worst = max(worst, abs(measured[i] - reference[i] - intended))
            }
            return worst
        }

        // Which Q → octaves mapping fits Apple's peak filter. Shelves have no Q setting, so they can't tell.
        let peaks = filters.filter { $0.kind == .peak }
        var peakError: [BandwidthMapping: Double] = [:]
        var best = current
        if !peaks.isEmpty {
            for mapping in BandwidthMapping.allCases {
                let measured = try measure(peaks, mapping: mapping)
                peakError[mapping] = deviation(measured, peaks)
            }
            best = BandwidthMapping.allCases.min {
                (peakError[$0] ?? .infinity) < (peakError[$1] ?? .infinity)
            } ?? current
        }

        let combined = try measure(filters, mapping: best)
        let total = deviation(combined, filters)
        var worstFilter: EQFilter?
        var worstError = 0.0
        for filter in filters {
            let measured = try measure([filter], mapping: best)
            let error = deviation(measured, [filter])
            if error > worstError {
                worstError = error
                worstFilter = filter
            }
        }
        return Report(maxErrorDB: total, peakErrorDB: peakError, bestMapping: best,
                      worstFilter: worstFilter, worstFilterErrorDB: worstError)
    }

    /// Renders a single-sample click through the EQ and returns `length` samples of what comes out.
    private static func impulseResponse(engine: AVAudioEngine, player: AVAudioPlayerNode, eq: AVAudioUnitEQ,
                                        format: AVAudioFormat) throws -> [Float] {
        guard let click = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1),
              let out = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat,
                                         frameCapacity: engine.manualRenderingMaximumFrameCount),
              let clickData = click.floatChannelData else { throw CheckError.setup }
        click.frameLength = 1
        clickData[0][0] = 1
        player.stop()
        eq.reset()
        player.scheduleBuffer(click, completionHandler: nil)
        player.play()
        var ir: [Float] = []
        ir.reserveCapacity(length)
        while ir.count < length {
            let frames = AVAudioFrameCount(min(Int(out.frameCapacity), length - ir.count))
            let status = try engine.renderOffline(frames, to: out)
            guard status == .success, let data = out.floatChannelData, out.frameLength > 0 else {
                throw CheckError.render
            }
            ir.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
        }
        return ir
    }

    /// Level in dB of `ir` at each check frequency (FFT, nearest bin).
    private static func spectrumDB(_ ir: [Float]) throws -> [Double] {
        let n = ir.count
        let half = n / 2
        let log2n = vDSP_Length(log2(Double(n)).rounded())
        guard n == 1 << Int(log2n), let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            throw CheckError.setup
        }
        defer { vDSP_destroy_fftsetup(setup) }
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var magnitude = [Float](repeating: 0, count: half)
        real.withUnsafeMutableBufferPointer { realPtr in
            imag.withUnsafeMutableBufferPointer { imagPtr in
                var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                ir.withUnsafeBufferPointer { src in
                    src.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                vDSP_zvabs(&split, 1, &magnitude, 1, vDSP_Length(half))
            }
        }
        return EQMath.checkFrequencies.map { f in
            let bin = min(max(1, Int((f * Double(n) / sampleRate).rounded())), half - 1)
            // vDSP's real FFT gives twice the DFT.
            return 20 * log10(max(Double(magnitude[bin]) / 2, 1e-12))
        }
    }
}
