import AVKit
import MediaPlayer
import SwiftUI

enum Theme {
    /// Warm red accent (this app's own colour).
    static let accent = Color(red: 0.98, green: 0.22, blue: 0.33)
    static let cornerSmall: CGFloat = 6
    static let cornerLarge: CGFloat = 10
}

// MARK: - Artwork

struct ArtworkView: View {
    let key: String?
    var size: CGFloat? = nil
    var cornerRadius: CGFloat = Theme.cornerSmall
    /// Pixel size to decode; defaults to 3x the view size.
    var pixels: Int? = nil
    /// Album, artist or playlist name: without a cover, its initials are shown on a colour of its own.
    var title: String? = nil

    @State private var image: UIImage?
    @State private var loadedKey: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(key: String?, size: CGFloat? = nil, cornerRadius: CGFloat = Theme.cornerSmall, pixels: Int? = nil,
         title: String? = nil) {
        self.key = key
        self.size = size
        self.cornerRadius = cornerRadius
        self.pixels = pixels
        self.title = title
        // A cover already in memory is there from the first frame: no placeholder blink in grids or Cover Flow.
        let cached = key.flatMap {
            ArtworkStore.shared.cachedImage(for: $0, maxPixels: ArtworkView.decodePixels(pixels, size))
        }
        _image = State(initialValue: cached)
        _loadedKey = State(initialValue: cached == nil ? nil : key)
    }

    private static func decodePixels(_ pixels: Int?, _ size: CGFloat?) -> Int { pixels ?? Int((size ?? 200) * 3) }

    var body: some View {
        ZStack {
            if let image {
                // In an overlay, a cover that isn't square is cropped instead of making the tile taller.
                Color.clear.overlay {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        // A new picture fades over the one before (see load()).
                        .id(loadedKey)
                        .transition(.opacity)
                }
            } else if let title, key == nil || loadedKey == key {
                PlaceholderCover(title: title)
            } else {
                LinearGradient(colors: [Color(.systemGray4), Color(.systemGray5)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note")
                    .font(.system(size: (size ?? 120) * 0.35, weight: .regular))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .contentShape(Rectangle())  // the cropped part must not take clicks meant for the next tile
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .task(id: key) { await load() }
    }

    private func load() async {
        guard let key else {
            image = nil
            return
        }
        if loadedKey == key, image != nil { return }
        let px = ArtworkView.decodePixels(pixels, size)
        // In memory: shown at once, without a fade, so scrolling and Cover Flow stay quick.
        if let cached = ArtworkStore.shared.cachedImage(for: key, maxPixels: px) {
            image = cached
            loadedKey = key
            return
        }
        let img = await Task.detached(priority: .userInitiated) {
            ArtworkStore.shared.image(for: key, maxPixels: px)
        }.value
        // Another cover was asked for meanwhile: that one's own load shows it.
        guard !Task.isCancelled else { return }
        // Read from disk: a short fade. It starts the moment the picture is ready, as the swap did before.
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
            image = img
            loadedKey = key
        }
    }
}

/// Stands in for a missing cover: initials on a dark colour that is always the same for the same name.
struct PlaceholderCover: View {
    let title: String

    /// Background and text colour. Every pair has a contrast of at least 4.5:1.
    private static let palette: [(back: UInt32, front: UInt32)] = [
        (0x5B3A1E, 0xF3C98B), (0x1F3F4A, 0xA9D8E0), (0x4B2440, 0xEDB3D6), (0x27452F, 0xB4DDB9),
        (0x3A3560, 0xC3BCF5), (0x5A2A26, 0xF2B5A8), (0x57480F, 0xF1DC87), (0x1E3A60, 0xAFCDF5),
    ]

    var body: some View {
        let pair = PlaceholderCover.palette[PlaceholderCover.colorIndex(for: title)]
        let front = Color(rgb: pair.front)
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let large = side >= 100
            ZStack(alignment: large ? .bottomLeading : .center) {
                Color(rgb: pair.back)
                if large {
                    // Record grooves around the top right corner, drawn in a Canvas so nothing leaves the tile.
                    Canvas { context, size in
                        for i in 1..<6 {
                            let radius = side * CGFloat(i) * 0.15
                            let circle = CGRect(x: size.width - radius, y: -radius, width: radius * 2, height: radius * 2)
                            context.stroke(Path(ellipseIn: circle), with: .color(front.opacity(0.4)),
                                           lineWidth: max(0.5, side * 0.005))
                        }
                    }
                }
                Text(PlaceholderCover.initials(of: title))
                    .font(.system(size: side * (large ? 0.26 : 0.36), weight: .bold))
                    .foregroundStyle(front)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(large ? side * 0.08 : 0)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .accessibilityHidden(true)
    }

    /// First letters of the first two words ("Hotel California" gives HC), or a note when there are none.
    static func initials(of title: String) -> String {
        let words = title.split { !$0.isLetter && !$0.isNumber && !$0.unicodeScalars.contains { $0.properties.isGraphemeExtend } }
        let letters = words.prefix(2).compactMap(\.first).map { String($0).uppercased() }.joined()
        return letters.isEmpty ? "♪" : letters
    }

    /// Same name, same colour in every launch (String.hashValue changes).
    static func colorIndex(for title: String) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in title.lowercased().utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return Int(hash % UInt64(palette.count))
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }
}

// MARK: - Player panels opened from the menu bar

/// Cmd+L (lyrics), Cmd+E (Equalizer) and the docked player's buttons ask here; the screen in front opens the panel.
@Observable
final class PlayerPanelRequest {
    static let shared = PlayerPanelRequest()

    enum Panel { case lyrics, queue, equalizer }
    var pending: Panel?
}

extension PlayerPanelRequest: @unchecked Sendable {}

// MARK: - Mac look

/// Mac: no gray box around a control, only a soft highlight under the pointer.
private struct FlatControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { HoverBody(configuration: configuration) }

    private struct HoverBody: View {
        let configuration: Configuration
        @State private var hovering = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.primary.opacity(configuration.isPressed ? 0.18 : (hovering ? 0.10 : 0)))
                )
                .opacity(configuration.isPressed ? 0.8 : 1)
                // The highlight fades in and out instead of blinking; a press shows at once and lets go softly.
                .animation(reduceMotion ? nil : .easeOut(duration: configuration.isPressed ? 0.05 : 0.15),
                           value: configuration.isPressed)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

extension View {
    /// Mac Catalyst draws buttons and menus with gray boxes by default. Nothing changes on iPhone and iPad.
    @ViewBuilder
    func macFlatControls() -> some View {
        #if targetEnvironment(macCatalyst)
        self.buttonStyle(FlatControlStyle())
            .menuStyle(.button)
            .menuIndicator(.hidden)
        #else
        self
        #endif
    }

    /// Lets lyrics fade out at the top and bottom instead of being cut off.
    func lyricsEdgeFade(_ height: CGFloat) -> some View {
        mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: height)
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: height)
            }
        }
    }
}

/// Top left button of a small window. On the Mac the toolbar draws it as a small round button, which cuts
/// a word to "C…", so the Mac shows an ✕ (the title stays its name for VoiceOver and its tooltip; Esc works too).
struct SheetCloseButton: View {
    let title: String
    var action: () -> Void

    var body: some View {
        #if targetEnvironment(macCatalyst)
        Button(action: action) {
            Label(title, systemImage: "xmark")
                .labelStyle(.iconOnly)
        }
        .help(title)
        .keyboardShortcut(.cancelAction)
        #else
        Button(title, action: action)
        #endif
    }
}

/// Pastes text from the clipboard.
struct PasteTextButton: View {
    var onPaste: (String) -> Void

    var body: some View {
        #if targetEnvironment(macCatalyst)
        // The system's paste button stays empty in a Mac form.
        Button {
            if let text = UIPasteboard.general.string { onPaste(text) }
        } label: {
            Label("Paste", systemImage: "doc.on.clipboard")
        }
        #else
        // Reads the clipboard without iOS's "Allow Paste" question.
        PasteButton(payloadType: String.self) { strings in
            guard let pasted = strings.first else { return }
            Task { @MainActor in onPaste(pasted) }
        }
        #endif
    }
}

/// "Artist · Album", or one of them when they are the same or one is empty.
func artistAlbumLine(_ artist: String, _ album: String) -> String {
    let a = artist.trimmingCharacters(in: .whitespacesAndNewlines)
    let b = album.trimmingCharacters(in: .whitespacesAndNewlines)
    if a.isEmpty { return b }
    if b.isEmpty || a.caseInsensitiveCompare(b) == .orderedSame { return a }
    return "\(a) · \(b)"
}

// MARK: - Quality badges

struct QualityBadge: View {
    let label: String
    var compact = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: compact ? 9 : 11, weight: .semibold))
            Text(label)
                .font(.system(size: compact ? 10 : 12, weight: .semibold))
        }
        .padding(.horizontal, compact ? 5 : 7)
        .padding(.vertical, compact ? 2 : 3)
        .foregroundStyle(.secondary)
        .background(Capsule().fill(Color.secondary.opacity(0.15)))
    }

    private var icon: String {
        if label.hasPrefix("DSD") { return "waveform.path" }
        if label.contains("Lossless") { return "waveform" }
        return "music.note"
    }
}

// MARK: - Track rows

/// The icon morphs into its new one (play and pause, repeat and repeat one, lyrics on and off).
/// With Reduce Motion it just changes.
private struct SymbolSwap: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if reduceMotion { content } else { content.contentTransition(.symbolEffect(.replace)) }
    }
}

/// A small bounce each time `trigger` goes up. Give it a count of taps, never the state itself, so a row that
/// scrolls into view, is reused or shows another song never bounces. Nothing with Reduce Motion.
private struct TapBounce: ViewModifier {
    let trigger: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if reduceMotion { content } else { content.symbolEffect(.bounce, value: trigger) }
    }
}

extension View {
    func symbolSwap() -> some View { modifier(SymbolSwap()) }
    func tapBounce(_ trigger: Int) -> some View { modifier(TapBounce(trigger: trigger)) }
}

struct TrackRow: View {
    @Environment(PlayerController.self) private var player
    let track: Track
    var showArtwork = true
    var number: Int? = nil
    /// Taps on this row's heart (it bounces only for a tap).
    @State private var heartTaps = 0

    var body: some View {
        HStack(spacing: 12) {
            if let number {
                ZStack {
                    if isCurrent {
                        NowPlayingBars(animating: player.isPlaying)
                    } else {
                        Text("\(number)")
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 24)
            } else if showArtwork {
                ArtworkView(key: track.artworkKey, size: 48, cornerRadius: 5, title: track.displayAlbum)
                    .overlay {
                        if isCurrent {
                            RoundedRectangle(cornerRadius: 5).fill(.black.opacity(0.35))
                            NowPlayingBars(animating: player.isPlaying).foregroundStyle(.white)
                        }
                    }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(track.displayTitle)
                    .font(.body)
                    .foregroundStyle(isCurrent ? Theme.accent : .primary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if track.isHiRes {
                        QualityBadge(label: track.isDSD ? track.qualityLabel : "Hi-Res", compact: true)
                    }
                    Text(number == nil ? artistAlbumLine(track.displayArtist, track.displayAlbum) : track.displayArtist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            // Tapping the heart only toggles it; the borderless style keeps the tap from playing the row.
            let isFavourite = favourites.contains(track)
            Button {
                heartTaps += 1
                favourites.toggle(track)
            } label: {
                Image(systemName: isFavourite ? "heart.fill" : "heart")
                    .symbolSwap()
                    .tapBounce(heartTaps)
                    .font(.subheadline)
                    .foregroundStyle(isFavourite ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(HierarchicalShapeStyle.tertiary))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isFavourite ? "Remove from Favourites" : "Add to Favourites")
            Text(formatTime(track.duration))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        // Swipe right on a song to heart it (or un-heart it). Only works inside a List.
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            let isFavourite = favourites.contains(track)
            Button { favourites.toggle(track) } label: {
                Label(isFavourite ? "Remove from Favourites" : "Favourite",
                      systemImage: isFavourite ? "heart.slash" : "heart")
            }
            .tint(isFavourite ? .gray : Theme.accent)
        }
    }

    private var favourites: FavouritesStore { FavouritesStore.shared }
    private var isCurrent: Bool { player.current?.track.id == track.id }
}

struct TrackContextMenu: View {
    @Environment(PlayerController.self) private var player
    @Environment(PlaylistStore.self) private var playlists
    let tracks: [Track]

    var body: some View {
        Button { player.playNext(tracks) } label: { Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") }
        Button { player.addToQueue(tracks) } label: { Label("Play Last", systemImage: "text.line.last.and.arrowtriangle.forward") }
        favouriteButton
        Menu {
            Button {
                playlists.requestNewPlaylist(paths: tracks.map(\.relativePath), suggestedName: suggestedName)
            } label: {
                Label("New Playlist…", systemImage: "plus")
            }
            ForEach(playlists.byName) { playlist in
                Button(playlist.name) { playlists.add(tracks.map(\.relativePath), to: playlist.id) }
            }
        } label: {
            Label("Add to Playlist", systemImage: "text.badge.plus")
        }
        if let track = coverTarget {
            Button { CoverRequest.shared.track = track } label: {
                Label(tracks.contains { $0.artworkKey != nil } ? "Change Cover…" : "Find Cover…", systemImage: "photo")
            }
        }
        if tracks.count == 1, let track = tracks.first {
            Button { TrackDetailsRequest.shared.track = track } label: {
                Label("Track Details", systemImage: "info.circle")
            }
        }
    }

    /// The song whose cover the menu can find or change: one song, or an album (all songs share one cover).
    /// Not for songs streamed from another device or mirrored ones.
    private var coverTarget: Track? {
        guard let first = tracks.first, CoverStore.canHaveCover(first) else { return nil }
        if tracks.count == 1 { return first }
        let owner = CoverStore.ownerKey(for: first)
        return tracks.allSatisfy({ CoverStore.ownerKey(for: $0) == owner }) ? first : nil
    }

    @ViewBuilder
    private var favouriteButton: some View {
        let store = FavouritesStore.shared
        if tracks.count == 1, let track = tracks.first {
            if store.contains(track) {
                Button { store.toggle(track) } label: { Label("Remove from Favourites", systemImage: "heart.slash") }
            } else {
                Button { store.toggle(track) } label: { Label("Add to Favourites", systemImage: "heart") }
            }
        } else if !tracks.isEmpty {
            if store.allContained(tracks) {
                Button { store.remove(tracks) } label: { Label("Remove All from Favourites", systemImage: "heart.slash") }
            } else {
                Button { store.add(tracks) } label: { Label("Add All to Favourites", systemImage: "heart") }
            }
        }
    }

    /// The album's name when the songs are all from one album.
    private var suggestedName: String {
        guard tracks.count > 1, let album = tracks.first?.displayAlbum,
              tracks.allSatisfy({ $0.displayAlbum == album }) else { return "" }
        return album
    }
}

/// Animated equalizer bars for the playing row.
struct NowPlayingBars: View {
    var animating: Bool
    @State private var phase = false

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .frame(width: 3, height: animating ? (phase ? heights[i] : heights[3 - i]) : 4)
            }
        }
        .frame(width: 18, height: 14, alignment: .bottom)
        .foregroundStyle(Theme.accent)
        .onAppear { startAnimation() }
        .onChange(of: animating) { startAnimation() }
    }

    private let heights: [CGFloat] = [6, 14, 9, 12]

    private func startAnimation() {
        guard animating else { return }
        withAnimation(.easeInOut(duration: 0.45).repeatForever(autoreverses: true)) { phase.toggle() }
    }
}

// MARK: - System controls

#if targetEnvironment(macCatalyst)
struct SystemVolumeSlider: View {
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "hifispeaker.2")
                .font(.caption)
            Text("\(AudioSessionManager.routeName) · Controlled via Mac / DAC Volume")
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(.white.opacity(0.75))
        .frame(maxWidth: .infinity)
    }
}
#else
/// System volume slider (controls the iPhone or the USB DAC's hardware volume).
struct SystemVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView(frame: .zero)
        v.showsVolumeSlider = true
        return v
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}
#endif

/// AirPlay / output speaker picker (lists MacBook Pro Speakers, HomePod, AirPods, etc.).
struct RoutePickerButton: UIViewRepresentable {
    var tint: UIColor = UIColor.white.withAlphaComponent(0.82)

    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.prioritizesVideoDevices = false
        v.tintColor = tint
        v.activeTintColor = UIColor(Theme.accent)
        return v
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = tint
    }
}

// MARK: - Bit-perfect banner

struct BitPerfectBanner: View {
    @Environment(PlayerController.self) private var player

    var body: some View {
        VStack {
            if let text = player.bitPerfectBanner {
                HStack(spacing: 8) {
                    Image(systemName: icon)
                        .foregroundStyle(color)
                    Text(text)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
                .padding(.top, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer()
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: player.bitPerfectBanner)
        .allowsHitTesting(false)
    }

    private var icon: String {
        switch player.bannerKind {
        case .bitPerfect: return "checkmark.seal.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .transmitter: return "dot.radiowaves.left.and.right"
        }
    }

    private var color: Color {
        switch player.bannerKind {
        case .bitPerfect: return .green
        case .warning: return .orange
        case .transmitter: return .blue
        }
    }
}

// MARK: - Formatting

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "--:--" }
    let s = Int(seconds.rounded(.down))
    if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
    return String(format: "%d:%02d", s / 60, s % 60)
}

func formatDurationLong(_ seconds: Double) -> String {
    let minutes = Int((seconds / 60).rounded())
    if minutes >= 60 { return "\(minutes / 60) hr \(minutes % 60) min" }
    return "\(minutes) min"
}

extension OutputStatus {
    /// One-line description of what the DAC receives.
    var summary: String {
        guard outputRate > 0 else { return "" }
        if isBluetooth { return "Bluetooth · AAC (iOS limit)" }
        if isTransmitter {
            let onlyHeadroom = headroomDB < 0 && !replayGainApplied && !eqActive && !loudnessActive
                && downmixedFromChannels == 0 && decodedCodec.isEmpty && !isDSDConversion && !resampledByApp && !resampledBySystem
            let head = isBitPerfectToTransmitter ? "Bit-perfect to transmitter"
                : (onlyHeadroom ? String(format: "%.1f dB headroom", headroomDB) : pathSummary)
            return head + " · then Bluetooth codec"
        }
        if isDoP { return volumeBelowMax ? "DoP · set \(AudioSessionManager.deviceWord) volume to max" : "DoP · native DSD to DAC" }
        if isBitPerfect { return "Bit-perfect · \(Track.rateString(outputRate))" }
        return pathSummary
    }

    /// What happens to the rate on the way: DSD conversion, upsampling or rate conversion.
    private var pathSummary: String {
        if !decodedCodec.isEmpty {
            return "\(decodedCodec) → PCM \(Track.rateString(outputRate))"
        }
        if isDSDConversion && !resampledByApp && !resampledBySystem {
            return "DSD → PCM \(Track.rateString(outputRate))"
        }
        if resampledByApp && upsampleRequested && outputRate > nativeRate {
            return "Upsampled \(Track.rateString(nativeRate)) → \(Track.rateString(outputRate))"
        }
        if resampledByApp || resampledBySystem {
            return "Converted \(Track.rateString(nativeRate)) → \(Track.rateString(outputRate))"
        }
        return Track.rateString(outputRate)
    }

    var detailLines: [(String, String)] {
        var lines: [(String, String)] = []
        lines.append(("Output", routeName.isEmpty ? "—" : routeName + (isUSB ? " (USB)" : "")))
        if outputKind != .none { lines.append(("Device type", outputKind.label)) }
        lines.append(("Output rate", Track.rateString(outputRate)))
        lines.append(("Source rate", Track.rateString(nativeRate)))
        if isDoP { lines.append(("DSD", "DoP: native DSD sent to the DAC")) }
        if isDSDConversion {
            lines.append(("DSD", dsdUltrasonicFiltered ? "Converted to PCM + 50 kHz Scarlet Book filter" : "Converted to PCM in the app"))
        }
        if let dsdGainDB {
            let gain = dsdGainDB == 0 ? "0 dB" : String(format: "%+.1f dB", dsdGainDB)
            lines.append(("DSD gain", dsdGainIsAuto ? gain + " (Auto)" : gain))
        }
        if !decodedCodec.isEmpty {
            lines.append(("Decoding", "\(decodedCodec) → PCM \(Track.rateString(nativeRate)) (FFmpeg)"))
        }
        if downmixedFromChannels > 2 {
            lines.append(("Channel downmix", "\(downmixedFromChannels) ch → Stereo (safe headroom)"))
        }
        if resampledByApp {
            lines.append(("Rate conversion", upsampleRequested && outputRate > nativeRate
                ? "Upsampled, Mastering-quality converter"
                : "Mastering-quality (output can't run at source rate)"))
        }
        if resampledBySystem { lines.append(("Rate conversion", "Done by iOS")) }
        lines.append(("EQ", eqActive ? (eqName.isEmpty ? "On" : eqName) : "Off"))
        if loudnessActive {
            lines.append(("Adaptive loudness", "ISO 226:2023 · ~\(loudnessPhon) phon (low-volume contour)"))
        }
        lines.append(("ReplayGain", replayGainApplied ? "Applied" : "Off / 0 dB"))
        if isBluetooth || isTransmitter {
            if headroomDB < 0 {
                let suffix = headroomEstimated ? " (estimated; measuring true peak)" : " (from true peak)"
                lines.append(("Wireless headroom", String(format: "%.1f dB before the Bluetooth codec", headroomDB) + suffix))
            } else if headroomEnabled {
                let reason = headroomEstimated
                    ? "0.0 dB needed (ReplayGain below -1 dBFS)"
                    : "0.0 dB needed (from true peak; below -1 dBFS)"
                lines.append(("Wireless headroom", reason))
            } else {
                lines.append(("Wireless headroom", "Off"))
            }
        }
        if isBluetooth { lines.append(("Bluetooth", "iOS re-encodes to AAC; not lossless")) }
        if spatialAudio && (isBluetooth || outputKind == .airPodsMaxUSB) {
            lines.append(("Spatial Audio", "On: iOS reshapes the sound. For the most faithful sound, turn it off in Control Center (hold the volume slider, then Spatial Audio)."))
        } else if isBluetooth {
            lines.append(("Spatial Audio", "Off"))
        }
        if isTransmitter {
            lines.append(("Bluetooth transmitter",
                          (isBitPerfectToTransmitter ? "Bit-perfect to the transmitter" : "PCM to the transmitter")
                          + ", then Bluetooth codec (lossy; LDAC up to 990 kbps)"))
        }
        // On AirPods, EarPods and the iPhone speaker the iPhone volume is the normal way to set the level.
        if volumeBelowMax && (isDoP || isTransmitter || outputKind == .usbDAC) {
            let note: String
            if isDoP {
                note = "Below max: DoP may turn to noise. Turn it to max."
            } else if isTransmitter {
                note = "Below max: iOS may scale the samples before the transmitter."
            } else {
                note = "Below max: iOS may scale the samples. Max it and use the DAC's volume."
            }
            lines.append(("\(AudioSessionManager.deviceWord) volume", note))
        }
        #if targetEnvironment(macCatalyst)
        if volumeBelowMax && (outputKind == .speaker || outputKind == .wiredHeadphones) {
            lines.append(("Mac volume", "Below max: macOS lowers the level after the app. Normal for listening."))
        }
        #endif
        if fading { lines.append(levelRising ? ("Level", "Rising softly") : ("Sleep timer", "Fading out, then pausing")) }
        lines.append(("Bit-perfect", isBitPerfect ? "Yes" : (isBitPerfectToTransmitter ? "To the transmitter only" : "No")))
        return lines
    }
}
