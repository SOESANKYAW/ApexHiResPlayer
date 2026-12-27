import Foundation

/// ISO 226:2023 volume-adaptive equal-loudness contour compensation for low-volume personal listening.
/// Maps iOS output volume below 85% (scaled 80 → 60 phon) onto 6 pure-peak EQ filters with automatic
/// anti-clipping pre-amp. Bypassed on USB DACs, USB Bluetooth transmitters, DoP, and loud volumes.
enum ISO226Loudness {
    static let bandCount = 6
    static let referencePhon: Double = 80.0
    static let minimumPhon: Double = 60.0
    static let bypassVolumeThreshold: Float = 0.85

    struct Contour: Equatable {
        let isActive: Bool
        let phon: Int
        let filters: [EQFilter]
        let preampDB: Float

        static let off = Contour(isActive: false, phon: 80, filters: [], preampDB: 0)
    }

    struct Band {
        let frequency: Double
        let alpha: Double
        let lU: Double
        let tF: Double
    }

    /// ISO 226:2023 Table 1 parameters across the 29 preferred one-third-octave frequencies (20 Hz to 12.5 kHz).
    static let bands: [Band] = [
        Band(frequency: 20.0,    alpha: 0.635, lU: -31.5, tF: 78.1),
        Band(frequency: 25.0,    alpha: 0.602, lU: -27.2, tF: 68.7),
        Band(frequency: 31.5,    alpha: 0.569, lU: -23.0, tF: 59.5),
        Band(frequency: 40.0,    alpha: 0.537, lU: -19.1, tF: 51.1),
        Band(frequency: 50.0,    alpha: 0.509, lU: -15.9, tF: 44.0),
        Band(frequency: 63.0,    alpha: 0.482, lU: -13.0, tF: 37.5),
        Band(frequency: 80.0,    alpha: 0.456, lU: -10.3, tF: 31.5),
        Band(frequency: 100.0,   alpha: 0.433, lU:  -8.1, tF: 26.5),
        Band(frequency: 125.0,   alpha: 0.412, lU:  -6.2, tF: 22.1),
        Band(frequency: 160.0,   alpha: 0.391, lU:  -4.5, tF: 17.9),
        Band(frequency: 200.0,   alpha: 0.373, lU:  -3.1, tF: 14.4),
        Band(frequency: 250.0,   alpha: 0.357, lU:  -2.0, tF: 11.4),
        Band(frequency: 315.0,   alpha: 0.343, lU:  -1.1, tF:  8.6),
        Band(frequency: 400.0,   alpha: 0.330, lU:  -0.4, tF:  6.2),
        Band(frequency: 500.0,   alpha: 0.320, lU:   0.0, tF:  4.4),
        Band(frequency: 630.0,   alpha: 0.311, lU:   0.3, tF:  3.0),
        Band(frequency: 800.0,   alpha: 0.303, lU:   0.5, tF:  2.2),
        Band(frequency: 1000.0,  alpha: 0.300, lU:   0.0, tF:  2.4),
        Band(frequency: 1250.0,  alpha: 0.295, lU:  -2.7, tF:  3.5),
        Band(frequency: 1600.0,  alpha: 0.292, lU:  -4.1, tF:  1.7),
        Band(frequency: 2000.0,  alpha: 0.290, lU:  -1.0, tF: -1.3),
        Band(frequency: 2500.0,  alpha: 0.290, lU:   1.7, tF: -4.2),
        Band(frequency: 3150.0,  alpha: 0.289, lU:   2.5, tF: -6.0),
        Band(frequency: 4000.0,  alpha: 0.289, lU:   1.2, tF: -5.4),
        Band(frequency: 5000.0,  alpha: 0.289, lU:  -2.1, tF: -1.5),
        Band(frequency: 6300.0,  alpha: 0.289, lU:  -7.1, tF:  6.0),
        Band(frequency: 8000.0,  alpha: 0.303, lU: -11.2, tF: 12.6),
        Band(frequency: 10000.0, alpha: 0.323, lU: -10.7, tF: 13.9),
        Band(frequency: 12500.0, alpha: 0.354, lU:  -3.1, tF: 12.3),
    ]

    /// ISO 226:2023 Formula (1): sound pressure level (dB SPL) of a pure tone at `band.frequency` for `phon`.
    static func splDB(band: Band, phon: Double) -> Double {
        let term1 = pow(4e-10, 0.3 - band.alpha) * (pow(10, 0.03 * phon) - pow(10, 0.072))
        let term2 = pow(10, band.alpha * (band.tF + band.lU) / 10.0)
        return (10.0 / band.alpha) * log10(term1 + term2) - band.lU
    }

    /// Gain change (dB, anchored to 0 dB at 1 kHz) needed at `phon` relative to `reference` phon.
    static func compensationDB(band: Band, phon: Double, reference: Double = referencePhon) -> Double {
        (splDB(band: band, phon: phon) - splDB(band: band, phon: reference)) - (phon - reference)
    }

    /// Maps normalized system output volume (`0...1`) to an estimated listening phon level (`60...80`).
    /// Quantized to 0.02 steps so minor volume jitter never spams the audio queue.
    static func estimatedPhon(forOutputVolume volume: Float) -> Double {
        let q = (Double(min(max(volume, 0), 1)) * 50.0).rounded() / 50.0
        if q >= Double(bypassVolumeThreshold) { return referencePhon }
        // Linearly maps 0.85 → 0.20 slider across 80 → 60 phon (clamped at 60 phon so bass never muddies).
        let drop = (Double(bypassVolumeThreshold) - q) / (Double(bypassVolumeThreshold) - 0.20)
        return max(minimumPhon, referencePhon - min(1.0, max(0.0, drop)) * (referencePhon - minimumPhon))
    }

    /// Fixed 6-band pure-peak filter basis fitted against ISO 226:2023 (using all-peak filters avoids Apple's
    /// non-RBJ shelf Q behaviour while matching 25 Hz–12.5 kHz within ~0.2 dB RMS across 60–80 phon).
    private static let peakBasis: [(frequency: Float, q: Float, gainAt60Phon: Float)] = [
        (25.0,    0.45,  8.72),
        (80.0,    0.55,  2.76),
        (220.0,   0.65,  2.10),
        (650.0,   0.80, -0.19),
        (4200.0,  0.70, -1.43),
        (15000.0, 0.65,  3.50),
    ]

    static func contour(forPhon phon: Double) -> Contour {
        if phon >= referencePhon - 0.25 { return .off }
        let clamped = max(minimumPhon, phon)
        let scale = Float((referencePhon - clamped) / (referencePhon - minimumPhon))
        let filters = peakBasis.map { spec in
            EQFilter(kind: .peak, frequency: spec.frequency, gain: spec.gainAt60Phon * scale, q: spec.q)
        }
        let preamp = -max(0, EQMath.maxBoostDB(filters))
        return Contour(isActive: true, phon: Int(clamped.rounded()), filters: filters, preampDB: preamp)
    }

    static func contour(forOutputVolume volume: Float) -> Contour {
        contour(forPhon: estimatedPhon(forOutputVolume: volume))
    }
}
