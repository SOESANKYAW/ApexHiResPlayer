import SwiftUI
import UIKit

/// The main colours of a cover, for the Now Playing background. Worked out from a 32×32 copy of the artwork
/// (a fraction of a millisecond) and remembered for the rest of the session. Only drawing: sound is never touched.
enum ArtworkPalette {
    /// Red, green, blue from 0 to 1.
    typealias RGB = SIMD3<Double>

    private static var cache: [String: [RGB]] = [:]
    private static let lock = NSLock()

    /// Up to five distinct colours, most important first, toned down so white text stays readable.
    /// Safe to call from any thread.
    static func colors(for key: String) -> [RGB]? {
        lock.lock()
        if let hit = cache[key] { lock.unlock(); return hit }
        lock.unlock()
        guard let image = ArtworkStore.shared.image(for: key, maxPixels: 96)?.cgImage,
              let raw = extract(image) else { return nil }
        let toned = raw.map(tone).map { readable($0) }
        lock.lock()
        cache[key] = toned
        lock.unlock()
        return toned
    }

    /// Extracts and caches palette colours from a remote artwork CGImage (for iPhone -> Mac Mirror).
    static func colors(for cgImage: CGImage, cacheKey: String) -> [RGB]? {
        lock.lock()
        if let hit = cache[cacheKey] { lock.unlock(); return hit }
        lock.unlock()
        guard let raw = extract(cgImage) else { return nil }
        let toned = raw.map(tone).map { readable($0) }
        lock.lock()
        cache[cacheKey] = toned
        lock.unlock()
        return toned
    }

    static func colors(for image: UIImage, cacheKey: String) -> [RGB]? {
        guard let cg = image.cgImage else { return nil }
        return colors(for: cg, cacheKey: cacheKey)
    }

    private static func extract(_ image: CGImage) -> [RGB]? {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }

        // Group similar colours (3 bits per channel = 512 groups) and average each group.
        var count = [Int](repeating: 0, count: 512)
        var sums = [RGB](repeating: .zero, count: 512)
        for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i + 3] > 128 {
            let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
            let bin = (r >> 5) << 6 | (g >> 5) << 3 | (b >> 5)
            count[bin] += 1
            sums[bin] += RGB(Double(r), Double(g), Double(b)) / 255
        }
        // Common colours first, with a bonus for colourful ones, so a small bright accent still counts.
        let groups: [(color: RGB, score: Double)] = (0..<512).compactMap { bin in
            guard count[bin] > 0 else { return nil }
            let c = sums[bin] / Double(count[bin])
            let saturation = (c.max() - c.min()) / max(c.max(), 0.001)
            return (c, Double(count[bin]) * (0.35 + saturation))
        }
        .sorted { $0.score > $1.score }

        var picked: [RGB] = []
        for group in groups where picked.count < 5 {
            if picked.allSatisfy({ distance($0, group.color) > 0.22 }) { picked.append(group.color) }
        }
        guard let first = picked.first else { return nil }
        // A one-colour cover: add a darker and a lighter shade so the gradient still has depth.
        if picked.count == 1 { picked += [first * 0.55, pointwiseMin(first * 1.35 + 0.05, RGB(1, 1, 1))] }
        if picked.count == 2 { picked.append((picked[0] + picked[1]) * 0.4) }
        return picked
    }

    /// Not too bright (white text on top), not pitch black, a little more colourful.
    private static func tone(_ c: RGB) -> RGB {
        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, a: CGFloat = 0
        UIColor(red: c.x, green: c.y, blue: c.z, alpha: 1).getHue(&h, saturation: &s, brightness: &v, alpha: &a)
        let out = UIColor(hue: h, saturation: min(1, s * 1.15), brightness: min(max(v, 0.14), 0.72), alpha: 1)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        out.getRed(&r, green: &g, blue: &b, alpha: &a)
        return RGB(r, g, b)
    }

    // MARK: Readability

    /// WCAG relative luminance of an sRGB colour.
    static func luminance(_ c: RGB) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.x) + 0.7152 * linear(c.y) + 0.0722 * linear(c.z)
    }

    static func contrast(_ a: RGB, _ b: RGB) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// Opacity of the dimmed lyric lines drawn in white on this background (LyricsView).
    static let dimmedTextOpacity = 0.5

    /// Darkens a colour, keeping its hue and saturation, just enough that white text has 4.5:1 contrast and
    /// the dimmed lyrics 3:1. Colours that already pass (dark covers) come back unchanged.
    static func readable(_ c: RGB, dimOpacity: Double = dimmedTextOpacity) -> RGB {
        func passes(_ x: RGB) -> Bool {
            let dimmed = x * (1 - dimOpacity) + RGB(1, 1, 1) * dimOpacity
            return contrast(RGB(1, 1, 1), x) >= 4.5 && contrast(dimmed, x) >= 3
        }
        if passes(c) { return c }
        var low = 0.0, high = 1.0
        for _ in 0..<20 {
            let mid = (low + high) / 2
            if passes(c * mid) { low = mid } else { high = mid }
        }
        return c * low
    }

    private static func distance(_ a: RGB, _ b: RGB) -> Double {
        let d = a - b
        return (d * d).sum().squareRoot()
    }
}

/// A soft gradient made from the cover's colours that slowly drifts, filling the screen behind Now Playing.
/// It fades to the new colours when the song changes. Its pace follows the cover's mood (dark, muted covers
/// drift calmly, bright colourful ones a little livelier), it glides to a stop when playback pauses, and it
/// stands still in Low Power Mode or with Reduce Motion on.
@available(iOS 18.0, *)
struct ColorBackground: View {
    let artworkKey: String?
    var isPlaying = true
    var artworkImage: UIImage? = nil
    var paletteCacheKey: String? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var clock = DriftClock()
    /// 0.6 (calm) to 1.4 (lively), from the cover's colours.
    @State private var mood = 1.0
    /// Paused long enough for the drift to have glided to a stop, so the timeline can stop drawing.
    @State private var settled = false

    /// The colours shown, and the previous song's colours fading out underneath.
    @State private var colors: [Color] = ColorBackground.fallback
    @State private var previous: [Color] = ColorBackground.fallback
    @State private var blend = 1.0
    /// The old colours are drawn only while they fade out: one mesh instead of two the rest of the time.
    @State private var fading = false
    /// The newest fade; an older one that ends late doesn't stop it.
    @State private var fadeID = 0
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    /// Dark grey with a hint of the app's accent, for songs without artwork.
    private static let fallback: [Color] = [
        Color(white: 0.16), Color(red: 0.25, green: 0.07, blue: 0.1), Color(white: 0.1),
    ]

    var body: some View {
        let still = lowPower || reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: still || settled)) { context in
            let p = points(at: still ? clock.phase : clock.advance(to: context.date, speed: isPlaying ? mood : 0))
            ZStack {
                if fading {
                    MeshGradient(width: 3, height: 3, points: p, colors: mesh(previous))
                }
                // A new song's colours fade in over the old ones.
                MeshGradient(width: 3, height: 3, points: p, colors: mesh(colors))
                    .opacity(blend)
            }
        }
        .task(id: "\(paletteCacheKey ?? artworkKey ?? "")|\(artworkImage != nil ? 1 : 0)") {
            let key = artworkKey
            let cacheKey = paletteCacheKey ?? artworkKey
            let cgImg = artworkImage?.cgImage
            let palette = await Task.detached(priority: .utility) { () -> [ArtworkPalette.RGB]? in
                if let cgImg, let cacheKey, !cacheKey.isEmpty {
                    return ArtworkPalette.colors(for: cgImg, cacheKey: cacheKey)
                }
                return key.flatMap { ArtworkPalette.colors(for: $0) }
            }.value
            let next = palette.map { $0.map { Color(red: $0.x, green: $0.y, blue: $0.z) } } ?? ColorBackground.fallback
            mood = palette.map(ColorBackground.mood) ?? 0.8
            guard next != colors else { return }
            previous = colors
            colors = next
            blend = 0
            fading = true
            fadeID += 1
            let id = fadeID
            withAnimation(.easeInOut(duration: 1.5)) { blend = 1 } completion: {
                if fadeID == id { fading = false }
            }
        }
        .task(id: isPlaying) {
            // Keep drawing while the drift slows down after a pause, then stop to save battery.
            if isPlaying {
                settled = false
            } else {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { settled = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    /// Colourful, bright covers drift a little faster than dark, muted ones.
    private static func mood(_ palette: [ArtworkPalette.RGB]) -> Double {
        guard !palette.isEmpty else { return 0.8 }
        let liveliness = palette.map { c -> Double in
            let high = c.max(), low = c.min()
            return high * (high > 0 ? (high - low) / high : 0)  // brightness × saturation
        }
        let average = liveliness.reduce(0, +) / Double(liveliness.count)
        return 0.6 + 0.8 * min(1, average / 0.5)
    }

    /// Nine colours for the 3×3 mesh: the main colour in the middle area, the others around it.
    private func mesh(_ list: [Color]) -> [Color] {
        let c = list.isEmpty ? ColorBackground.fallback : list
        func at(_ i: Int) -> Color { c[i % c.count] }
        return [
            at(1), at(0), at(2),
            at(3), at(0), at(4),
            at(2), at(1), at(3),
        ]
    }

    /// The four corners stay put; the edge points slide along their edge and the middle one wanders,
    /// each on its own slow cycle (20 to 37 seconds), so the pattern never visibly repeats.
    private func points(at t: Double) -> [SIMD2<Float>] {
        func wave(_ period: Double, _ phase: Double, _ reach: Float) -> Float {
            0.5 + reach * Float(sin(t * 2 * Double.pi / period + phase))
        }
        let top = wave(23, 0, 0.2), left = wave(29, 1, 0.2), right = wave(20, 4, 0.2), bottom = wave(27, 5, 0.2)
        let midX = wave(31, 2, 0.18), midY = wave(37, 3, 0.18)
        return [
            SIMD2<Float>(0, 0), SIMD2<Float>(top, 0), SIMD2<Float>(1, 0),
            SIMD2<Float>(0, left), SIMD2<Float>(midX, midY), SIMD2<Float>(1, right),
            SIMD2<Float>(0, 1), SIMD2<Float>(bottom, 1), SIMD2<Float>(1, 1),
        ]
    }
}

/// Drift time that speeds up and slows down smoothly instead of jumping, for example when playback pauses.
/// A plain class: advancing it while drawing must not trigger another redraw.
final class DriftClock {
    private(set) var phase = 0.0
    private var speed = 0.0
    private var last: Date?

    func advance(to date: Date, speed target: Double) -> Double {
        // A long gap (screen was paused or hidden) counts as one frame, so nothing jumps.
        let dt = min(0.1, max(0, last.map { date.timeIntervalSince($0) } ?? 0))
        last = date
        speed += (target - speed) * min(1, dt * 1.2)
        phase += dt * speed
        return phase
    }
}
