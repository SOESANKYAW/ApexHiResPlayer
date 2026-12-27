import SwiftUI

/// Isolated leaf scrubber view: observes `player.position` at 4 Hz inside this leaf ONLY,
/// preventing `NowPlayingView` (artwork, MeshGradient, bottom controls) from re-evaluating 4 times/second.
private struct NowPlayingScrubberLeafView: View {
    @Environment(PlayerController.self) private var player
    @Binding var isScrubbing: Bool
    var onShowOutputInfo: () -> Void

    @State private var scrubValue: Double = 0

    var body: some View {
        VStack(spacing: 6) {
            Slider(value: $scrubValue, in: 0...max(1, player.duration), onEditingChanged: { editing in
                isScrubbing = editing
                player.setScrubbing(editing)
                if !editing { player.seek(to: scrubValue) }
            })
            .tint(.white.opacity(0.9))

            HStack {
                Text(formatTime(scrubValue))
                Spacer()
                Button(action: onShowOutputInfo) {
                    qualityPill
                }
                .frame(minHeight: 36)
                .contentShape(Rectangle())
                .macFlatControls()
                .help("Signal Path")
                Spacer()
                Text("-" + formatTime(max(0, player.duration - scrubValue)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.7))
        }
        .onAppear { scrubValue = player.position }
        .onChange(of: player.position) {
            if !isScrubbing { scrubValue = player.position }
        }
    }

    private var qualityPill: some View {
        let track = player.current?.track
        let companion = CompanionSyncService.shared
        return HStack(spacing: 4) {
            if player.isDirectMacOutput {
                Image(systemName: player.directMacIsBitPerfect ? "checkmark.seal.fill" : "bolt.horizontal.fill")
                let routeText = player.directMacRouteSummary.isEmpty
                    ? "Hi-Res Direct → \(companion.activeDirectPeerName ?? "Device")"
                    : player.directMacRouteSummary
                Text(track.map { "\($0.qualityLabel) · \(routeText)" } ?? routeText)
            } else {
                let summary = player.status.summary
                Image(systemName: pillIcon)
                Text(track.map { "\($0.qualityLabel)" } ?? "")
                if !summary.isEmpty {
                    Text("· " + summary)
                }
            }
        }
        .font(.caption2.weight(.semibold))
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(.white.opacity(0.16)))
        .foregroundStyle(.white.opacity(0.9))
    }

    private var pillIcon: String {
        let s = player.status
        if s.isDoP && s.volumeBelowMax { return "exclamationmark.triangle.fill" }
        if s.isTransmitter { return "dot.radiowaves.left.and.right" }
        if s.isBitPerfect || s.isDoP { return "checkmark.seal.fill" }
        return "waveform"
    }
}

struct NowPlayingView: View {
    @Environment(PlayerController.self) private var player
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isScrubbing = false
    @State private var showQueue = false
    @State private var showLyrics = false
    @State private var showOutputInfo = false
    @State private var showHiResSyncSheet = false
    @State private var showEqualizer = false
    @State private var heartTaps = 0
    /// Mac and iPad: the quick Equalizer next to the music. The iPhone opens the full one.
    @State private var showEQPanel = false
    @State private var dragOffset: CGFloat = 0
    /// Landscape and at least 1180 pt wide: lyrics or the queue can share the space with the Equalizer.
    @State private var isWide = false
    /// The side panel turned on last: the one kept when the window gets too narrow for two.
    @State private var lastPanel: PanelKind?

    /// While the zoom transition is active its own swipe-down closes Now Playing (the card shrinks back
    /// into the bar). A second, manual drag on top of it slid the page rigidly and left a blank gap,
    /// so the manual drag is used only where the zoom has no swipe of its own: Reduce Motion, the iPad
    /// (the zoom from the dock offers no swipe-down there) and the Mac.
    private var usesManualSwipeToClose: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        reduceMotion || UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }

    var body: some View {
        GeometryReader { geo in
            Group {
                if geo.size.width > geo.size.height {
                    landscape(geo)
                } else {
                    portrait(geo)
                }
            }
            .foregroundStyle(.white)
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear { updateWidth(geo.size) }
            .onChange(of: geo.size) { _, size in updateWidth(size) }
            .background { background(size: geo.size) }
            .offset(y: max(0, dragOffset))
            .gesture(
                DragGesture()
                    .onChanged { v in if v.translation.height > 0 && !isScrubbing { dragOffset = v.translation.height } }
                    .onEnded { v in
                        if v.translation.height > 140 { dismiss() }
                        withAnimation(.spring) { dragOffset = 0 }
                    },
                isEnabled: usesManualSwipeToClose
            )
        }
        .sheet(isPresented: $showOutputInfo) {
            OutputInfoView()
                .environment(player)
                .environment(settings)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showHiResSyncSheet) {
            HiResSyncSheet()
                .environment(player)
                .environment(settings)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showEqualizer) {
            EqualizerSheet()
                .environment(player)
                .environment(settings)
        }
        .modifier(NewPlaylistPrompt())
        .modifier(TrackDetailsPresenter())
        .onAppear { openRequestedPanel(opening: true) }
        .onChange(of: PlayerPanelRequest.shared.pending) { openRequestedPanel(opening: false) }
    }

    /// Cmd+L and Cmd+E. `opening`: this screen was just opened for the request, so lyrics are shown, not toggled.
    private func openRequestedPanel(opening: Bool) {
        guard let panel = PlayerPanelRequest.shared.pending else { return }
        PlayerPanelRequest.shared.pending = nil
        guard !showOutputInfo, !showHiResSyncSheet, !showEqualizer else { return }
        switch panel {
        case .lyrics:
            setPanel(.lyrics, forceOn: opening)
        case .queue:
            setPanel(.queue, forceOn: opening)
        case .equalizer:
            openEqualizer()
        }
    }

    private func openEqualizer() {
        if CompanionSyncService.isReceiverDevice {
            setPanel(.equalizer)
        } else {
            showEqualizer = true
        }
    }

    // MARK: Side panels

    enum PanelKind { case lyrics, queue, equalizer }

    struct PanelState: Equatable {
        var lyrics = false
        var queue = false
        var equalizer = false

        func isOn(_ kind: PanelKind) -> Bool {
            switch kind {
            case .lyrics: return lyrics
            case .queue: return queue
            case .equalizer: return equalizer
            }
        }

        mutating func set(_ kind: PanelKind, _ on: Bool) {
            switch kind {
            case .lyrics: lyrics = on
            case .queue: queue = on
            case .equalizer: equalizer = on
            }
        }
    }

    /// Turns a panel on or off (`forceOn`: on whatever it was). Lyrics and the queue never show together; in a
    /// window that is not wide only one panel of the three is on, so turning one on turns the others off.
    static func panels(_ state: PanelState, toggling kind: PanelKind, forceOn: Bool = false, wide: Bool) -> PanelState {
        var s = state
        let on = forceOn || !state.isOn(kind)
        s.set(kind, on)
        guard on else { return s }
        if kind == .lyrics { s.queue = false }
        if kind == .queue { s.lyrics = false }
        if !wide {
            for other in [PanelKind.lyrics, .queue, .equalizer] where other != kind { s.set(other, false) }
        }
        return s
    }

    /// The window became narrower: with more than one panel on, keep the one opened last.
    static func panels(_ state: PanelState, fittedTo wide: Bool, last: PanelKind?) -> PanelState {
        let on = [PanelKind.lyrics, .queue, .equalizer].filter { state.isOn($0) }
        guard !wide, on.count > 1 else { return state }
        let keep = last.flatMap { on.contains($0) ? $0 : nil } ?? on[0]
        var s = PanelState()
        s.set(keep, true)
        return s
    }

    private var panelState: PanelState { PanelState(lyrics: showLyrics, queue: showQueue, equalizer: showEQPanel) }

    private func apply(_ s: PanelState) {
        showLyrics = s.lyrics
        showQueue = s.queue
        showEQPanel = s.equalizer
    }

    private func setPanel(_ kind: PanelKind, forceOn: Bool = false) {
        let next = Self.panels(panelState, toggling: kind, forceOn: forceOn, wide: isWide)
        if next.isOn(kind) { lastPanel = kind }
        withAnimation(panelAnimation) { apply(next) }
    }

    /// Lyrics, queue and Equalizer panels settle with a soft spring; with Reduce Motion they just appear.
    private var panelAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.88)
    }

    private func updateWidth(_ size: CGSize) {
        let wide = size.width > size.height && size.width >= 1180
        guard wide != isWide else { return }
        isWide = wide
        let fitted = Self.panels(panelState, fittedTo: wide, last: lastPanel)
        if fitted != panelState { withAnimation(panelAnimation) { apply(fitted) } }
    }

    /// What the player shows beside (landscape) or above (portrait) its controls.
    enum SidePanel { case none, text, equalizer, textAndEqualizer }

    /// `text`: lyrics or the queue are on. They share the space with the Equalizer only when the window is wide enough.
    static func sidePanel(text: Bool, equalizer: Bool, width: CGFloat) -> SidePanel {
        guard equalizer else { return text ? .text : .none }
        return text && width >= 1180 ? .textAndEqualizer : .equalizer
    }

    // MARK: Layouts

    private var eqPanel: some View {
        QuickEQPanel(onMore: { showEqualizer = true })
            .background(.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private var textPanel: some View {
        if showQueue { QueueView() } else { LyricsView() }
    }

    private func portrait(_ geo: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            if CompanionSyncService.isReceiverDevice {
                closeBar
                    .padding(.top, 8)
                    .padding(.bottom, 6)
            } else {
                handle
                    .padding(.top, 8)
                    .padding(.bottom, 14)
            }

            if showEQPanel {
                Spacer(minLength: 0)
                eqPanel
                    .frame(maxWidth: 420)
                    .transition(.opacity)
                Spacer(minLength: 0)
            } else if showQueue {
                QueueView()
                    .transition(.opacity)
            } else if showLyrics {
                LyricsView()
                    .transition(.opacity)
            } else {
                Spacer(minLength: 0)
                artwork(width: min(geo.size.width - 56, geo.size.height * 0.45))
                Spacer(minLength: 0)
            }

            trackInfo
                .padding(.top, 18)
            controls(compact: false)
                .padding(.bottom, max(10, geo.safeAreaInsets.bottom > 0 ? 0 : 10))
        }
        .padding(.horizontal, 24)
    }

    private func landscape(_ geo: GeometryProxy) -> some View {
        let panel = Self.sidePanel(text: showLyrics || showQueue, equalizer: showEQPanel, width: geo.size.width)
        let sidePanel = panel != .none
        let bigScreen = CompanionSyncService.isReceiverDevice
        // On a Mac or iPad the controls keep a comfortable width instead of stretching across the window.
        let controlsShare = panel == .textAndEqualizer ? 0.34 : (sidePanel ? 0.42 : 0.5)
        let controlsWidth = min(geo.size.width * controlsShare, bigScreen ? 520 : .infinity)
        let artworkHeight = geo.size.height - (bigScreen ? 120 : 32)
        return VStack(spacing: 0) {
            if bigScreen {
                closeBar
                    .padding(.top, 10)
            }
            landscapeColumns(panel: panel, bigScreen: bigScreen, controlsWidth: controlsWidth,
                             artworkWidth: max(80, min(artworkHeight, geo.size.width * 0.42)))
        }
        .padding(.horizontal, bigScreen ? 28 : 16)
        .padding(.bottom, bigScreen ? 20 : 6)
    }

    private func landscapeColumns(panel: SidePanel, bigScreen: Bool, controlsWidth: CGFloat, artworkWidth: CGFloat) -> some View {
        let sidePanel = panel != .none
        return HStack(spacing: bigScreen ? 44 : 28) {
            if !sidePanel {
                artwork(width: artworkWidth)
                    .frame(maxWidth: .infinity)
                    .transition(.opacity)
            }
            VStack(spacing: 0) {
                if !bigScreen {
                    handle
                        .padding(.top, 6)
                        .padding(.bottom, 6)
                }
                Spacer(minLength: 0)
                HStack(spacing: 12) {
                    if sidePanel {
                        ArtworkView(key: player.current?.track.artworkKey, size: 54, cornerRadius: 6, pixels: 200,
                                    title: player.current?.track.displayAlbum)
                    }
                    trackInfo
                }
                controls(compact: true)
                Spacer(minLength: 0)
            }
            .frame(width: controlsWidth)
            if panel == .text || panel == .textAndEqualizer {
                textPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            }
            if panel == .equalizer {
                eqPanel
                    .frame(maxWidth: 380)
                    .frame(maxWidth: .infinity)
                    .transition(.opacity)
            } else if panel == .textAndEqualizer {
                eqPanel
                    .frame(width: 320)
                    .transition(.opacity)
            }
        }
        .frame(maxHeight: .infinity)
    }

    /// iPhone: drag down or tap to close.
    private var handle: some View {
        Capsule()
            .fill(.white.opacity(0.45))
            .frame(width: 38, height: 5)
            .frame(maxWidth: .infinity, minHeight: 24)
            .contentShape(Rectangle())
            .onTapGesture { dismiss() }
    }

    /// Mac and iPad: a named Close button in the top left corner (Esc works too), and the panels on the right.
    private var closeBar: some View {
        HStack(spacing: 4) {
            Button { dismiss() } label: {
                Label("Close", systemImage: "chevron.down")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 36)
                    .background(Capsule().fill(.white.opacity(0.16)))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close Now Playing")
            Spacer(minLength: 12)
            ViewThatFits(in: .horizontal) {
                panelButtons(named: true)
                panelButtons(named: false)
            }
            .macFlatControls()
        }
    }

    private func panelButtons(named: Bool) -> some View {
        HStack(spacing: 4) {
            panelButton("Lyrics", icon: "quote.bubble", active: showLyrics && !showQueue, named: named) { toggleLyrics() }
            panelButton("Equalizer", icon: "slider.vertical.3", active: showEQPanel, named: named) { openEqualizer() }
            panelButton("Signal Path", icon: "waveform.badge.magnifyingglass", active: false, named: named) { showOutputInfo = true }
            panelButton("Queue", icon: "list.bullet", active: showQueue, named: named) { toggleQueue() }
        }
        .fixedSize()
    }

    private func panelButton(_ title: String, icon: String, active: Bool, named: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                if named { Text(title) }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white.opacity(active ? 1 : 0.8))
            .padding(.horizontal, 12)
            .frame(minWidth: 44, minHeight: 36)
            .background(.white.opacity(active ? 0.2 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(title)
    }

    private func toggleLyrics() { setPanel(.lyrics) }

    private func toggleQueue() { setPanel(.queue) }

    @ViewBuilder
    private func controls(compact: Bool) -> some View {
        NowPlayingScrubberLeafView(isScrubbing: $isScrubbing) {
            showOutputInfo = true
        }
        .padding(.top, compact ? 8 : 14)

        // The sleep countdown ticks on its own once a second: this view no longer redraws with the
        // position (the leaf scrubber does), so the caption needs its own clock.
        if player.sleepTimerEnd != nil {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if let caption = playbackCaption(at: context.date) {
                    captionView(caption, compact: compact)
                }
            }
        } else if let caption = playbackCaption(at: Date()) {
            captionView(caption, compact: compact)
        }
        #if !targetEnvironment(macCatalyst)
        let companion = CompanionSyncService.shared
        if !CompanionSyncService.isReceiverDevice {
            let activeCount = companion.activeDirectPeerIDs.count
            let connectedCount = companion.connectedReceivers.count
            let isMultiSynced = player.isDirectMacOutput && activeCount >= 2

            Button {
                showHiResSyncSheet = true
            } label: {
                HStack(spacing: 6) {
                    if companion.isTransferringToMac {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text("Streaming Hi-Res to \(companion.activeDirectSummaryName)… \(Int(companion.directTransferProgress * 100))%")
                    } else if isMultiSynced {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                        Image(systemName: "hifispeaker.2.fill")
                        Text("Hi-Res Sync · \(companion.activeDirectSummaryName)")
                    } else if player.isDirectMacOutput {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                        Image(systemName: "bolt.horizontal.fill")
                        Text("Hi-Res Direct · \(companion.activeDirectSummaryName)")
                    } else if connectedCount > 0 {
                        Image(systemName: "hifispeaker.2.fill")
                        Text("Hi-Res Connect · \(connectedCount) Ready")
                    } else {
                        Image(systemName: "hifispeaker.2")
                        Text("Hi-Res Connect · Waiting")
                    }

                    if !companion.isTransferringToMac {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .opacity(0.75)
                    }
                }
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(connectedCount == 0 && !player.isDirectMacOutput ? .white.opacity(0.78) : .white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .background(
                    Capsule().fill(
                        player.isDirectMacOutput
                            ? Theme.accent.opacity(0.88)
                            : (connectedCount > 0 ? Color.white.opacity(0.18) : Color.white.opacity(0.12))
                    )
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                isMultiSynced ? "Hi-Res Sync, \(companion.activeDirectSummaryName)"
                    : (player.isDirectMacOutput ? "Hi-Res Direct, \(companion.activeDirectSummaryName)"
                       : (connectedCount > 0 ? "Hi-Res Connect, \(connectedCount) Ready" : "Hi-Res Connect, Waiting"))
            )
            .padding(.top, compact ? 4 : 8)
        }
        #endif
        transport
            .macFlatControls()
            .padding(.vertical, compact ? 8 : 20)
        SystemVolumeSlider()
            .frame(height: 32)
            .padding(.horizontal, 4)
        if player.status.isDoP {
            Text(player.status.volumeBelowMax
                 ? "DoP: turn volume to MAX, use your DAC's volume"
                 : "DoP: keep volume at max, use your DAC's volume")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(player.status.volumeBelowMax ? Color.orange : Color.white.opacity(0.65))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
        bottomBar
            .macFlatControls()
            .padding(.top, compact ? 8 : 12)
    }

    // MARK: Pieces

    private func background(size: CGSize) -> some View {
        let side = max(size.width, size.height) * 1.25
        let key = player.current?.track.artworkKey
        return Color.black
            .overlay {
                if settings.colorBackground {
                    if #available(iOS 18.0, macCatalyst 18.0, *) {
                        ColorBackground(artworkKey: key, isPlaying: player.isPlaying)
                    } else {
                        blurredArtwork(key, side: side)
                    }
                } else {
                    blurredArtwork(key, side: side)
                }
            }
            .overlay {
                LinearGradient(colors: [.black.opacity(0.1), .black.opacity(0.62)], startPoint: .top, endPoint: .bottom)
            }
            .ignoresSafeArea()
    }

    @ViewBuilder
    private func blurredArtwork(_ key: String?, side: CGFloat) -> some View {
        if let key {
            ArtworkView(key: key, size: side, cornerRadius: 0, pixels: 200)
                .blur(radius: 70)
                .opacity(0.9)
        }
    }

    private func artwork(width: CGFloat) -> some View {
        ArtworkView(key: player.current?.track.artworkKey, size: width, cornerRadius: Theme.cornerLarge, pixels: 1400,
                    title: player.current?.track.displayAlbum)
            .overlay(alignment: .bottomTrailing) { addCoverButton(width: width) }
            .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
            .scaleEffect(player.isPlaying ? 1 : 0.84)
            .animation(.spring(response: 0.45, dampingFraction: 0.7), value: player.isPlaying)
    }

    /// On the stand-in cover of a song without one: opens the Cover sheet. The cover's swipes still work around it.
    @ViewBuilder
    private func addCoverButton(width: CGFloat) -> some View {
        if let track = player.current?.track, track.artworkKey == nil, CoverStore.canHaveCover(track), width >= 120 {
            Button { CoverRequest.shared.track = track } label: {
                Label("Add Cover", systemImage: "photo.badge.plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(.black.opacity(0.45)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 0.5))
                    .frame(minHeight: 44)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(10)
            .accessibilityLabel("Add Cover")
            .accessibilityHint("Finds a cover for this album, or uses your own picture")
            .help("Find a cover, or use your own picture")
        }
    }

    private var trackInfo: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(player.current?.track.displayTitle ?? "Not Playing")
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Text(player.current?.track.displayArtist ?? "")
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
            }
            Spacer()
            if let track = player.current?.track {
                let isFavourite = FavouritesStore.shared.contains(track)
                Button {
                    heartTaps += 1
                    FavouritesStore.shared.toggle(track)
                } label: {
                    Image(systemName: isFavourite ? "heart.fill" : "heart")
                        .symbolSwap()
                        .font(.title2)
                        .foregroundStyle(isFavourite ? Theme.accent : .white.opacity(0.85))
                        // Only a tap bounces it, not the next song being a favourite.
                        .tapBounce(heartTaps)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(isFavourite ? "Remove from Favourites" : "Add to Favourites")
                Menu {
                    TrackContextMenu(tracks: [track])
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .font(.title2)
                        .symbolRenderingMode(.hierarchical)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More")
            }
        }
        .macFlatControls()
    }

    private var transport: some View {
        HStack {
            Spacer()
            Button { player.previous() } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 30))
                    .frame(width: 52, height: 52)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Previous Track")
            Spacer()
            Button { player.togglePlayPause() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 46))
                    .frame(width: 72, height: 60)
                    .symbolSwap()
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            Spacer()
            Button { player.next() } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 30))
                    .frame(width: 52, height: 52)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Next Track")
            Spacer()
        }
    }

    private func captionView(_ caption: String, compact: Bool) -> some View {
        Text(caption)
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.accent)
            .lineLimit(1)
            .padding(.top, compact ? 4 : 8)
    }

    /// A-B repeat and sleep timer, shown under the scrubber while either is on.
    private func playbackCaption(at now: Date) -> String? {
        var parts: [String] = []
        switch player.abState {
        case .off:
            break
        case .aSet:
            if let a = player.loopA { parts.append("A at \(formatTime(a)) · tap A-B again to set B") }
        case .looping:
            if let a = player.loopA, let b = player.loopB { parts.append("Repeating \(formatTime(a))–\(formatTime(b))") }
        }
        if let end = player.sleepTimerEnd {
            parts.append("Sleep in \(formatTime(max(0, end.timeIntervalSince(now))))")
        } else if player.sleepAtTrackEnd {
            parts.append("Sleep after this song")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Secondary bar with AirPlay / Speakers route picker restored (>= 44 x 44 pt hit targets across all slots).
    private var bottomBar: some View {
        // On a Mac or iPad the panels have their own buttons at the top of the window.
        let bigScreen = CompanionSyncService.isReceiverDevice
        return HStack(spacing: 2) {
            if !bigScreen {
                barButton("quote.bubble", label: "Lyrics", active: showLyrics) { toggleLyrics() }
            }
            barButton("shuffle", label: "Shuffle", active: settings.shuffle) {
                player.toggleShuffle()
            }
            barButton(settings.repeatMode == .one ? "repeat.1" : "repeat", label: "Repeat", active: settings.repeatMode != .off) {
                player.cycleRepeat()
            }
            #if !targetEnvironment(macCatalyst)
            RoutePickerButton(tint: UIColor.white.withAlphaComponent(0.82))
                .frame(width: 44, height: 44)
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityLabel("AirPlay and Audio Output Speakers")
            #endif
            toolsMenu
            if !bigScreen {
                barButton("list.bullet", label: "Queue", active: showQueue) { toggleQueue() }
            }
        }
        .font(.title3)
    }

    private func barButton(_ icon: String, label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .symbolSwap()
                .foregroundStyle(active ? Theme.accent : .white.opacity(0.75))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .help(label)
    }

    private var toolsMenu: some View {
        let toolsActive = player.sleepTimerActive || player.abState != .off
        return Menu {
            Section("A-B Passage Loop") {
                Button {
                    player.tapAB()
                } label: {
                    Label(
                        player.abState == .off ? "Set Loop Start (A)"
                            : (player.abState == .aSet ? "Set Loop End (B)" : "Clear A-B Loop"),
                        systemImage: "repeat.circle"
                    )
                }
                .disabled(player.current == nil)
            }
            Section("Sleep Timer") {
                if player.sleepTimerActive {
                    Button(role: .destructive) { player.cancelSleepTimer() } label: {
                        Label("Turn Off Sleep Timer", systemImage: "moon.zzz")
                    }
                }
                ForEach([15, 30, 45, 60], id: \.self) { minutes in
                    Button(minutes == 60 ? "Pause in 1 hour" : "Pause in \(minutes) minutes") {
                        player.setSleepTimer(minutes: minutes)
                    }
                }
                Button("Pause when this song ends") { player.setSleepTimerEndOfTrack() }
            }
            Section("Sound") {
                Button { openEqualizer() } label: {
                    Label("Equalizer…", systemImage: "slider.vertical.3")
                }
                Button { showOutputInfo = true } label: {
                    Label("Inspect Signal Path…", systemImage: "waveform.badge.magnifyingglass")
                }
            }
        } label: {
            Image(systemName: toolsActive ? "moon.stars.fill" : "moon.zzz")
                .symbolSwap()
                .foregroundStyle(toolsActive ? Theme.accent : .white.opacity(0.75))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Sleep timer, A-B loop and sound")
        .help("Sleep timer, A-B loop and sound")
    }
}

/// What reaches the DAC, step by step.
struct OutputInfoView: View {
    @Environment(PlayerController.self) private var player
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section { PureSoundRow() }
                if let t = player.current?.track {
                    Section("File") {
                        LabeledContent("Format", value: t.formatDetail)
                        LabeledContent("Channels", value: "\(t.channels)")
                        LabeledContent("File", value: t.fileName)
                    }
                    Section("Recommended for this file") {
                        ForEach(player.recommendations(for: t), id: \.self) { tip in
                            Label(tip, systemImage: "lightbulb")
                                .font(.subheadline)
                        }
                    }
                }
                Section("Signal path") {
                    ForEach(Array(player.status.detailLines.enumerated()), id: \.offset) { _, line in
                        LabeledContent(line.0, value: line.1)
                    }
                }
                Section {
                    NavigationLink {
                        EQView(onClose: { dismiss() })
                    } label: {
                        Label("Equalizer…", systemImage: "slider.vertical.3")
                    }
                }
                Section {
                    Text("Bit-perfect means the DAC receives the exact decoded samples from the file. On 24-bit / 48 kHz outputs (such as Apple USB-C EarPods), higher-rate PCM and DSD are cleanly converted down without ultrasonic DoP noise.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Signal Path")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
    }
}

/// The Equalizer on its own, over the player (Cmd+E, or the player's sound menu).
struct EqualizerSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            EQView(onClose: { dismiss() })
                .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }
}

struct QueueView: View {
    @Environment(PlayerController.self) private var player
    @Environment(PlaylistStore.self) private var playlists

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                Text("Playing Next")
                    .font(.headline)
                Spacer()
                if !player.queue.isEmpty {
                    Button {
                        playlists.requestNewPlaylist(paths: player.queue.map(\.track.relativePath))
                    } label: {
                        Label("Save Queue as Playlist", systemImage: "text.badge.plus")
                            .labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                    }
                    .font(.subheadline)
                }
                if !player.upNext.isEmpty {
                    Button("Clear") { player.clearUpNext() }
                        .font(.subheadline)
                        .frame(minHeight: 44)
                }
            }
            .foregroundStyle(.white)
            .macFlatControls()
            List {
                ForEach(player.upNext) { entry in
                    HStack(spacing: 12) {
                        ArtworkView(key: entry.track.artworkKey, size: 40, cornerRadius: 4, title: entry.track.displayAlbum)
                        VStack(alignment: .leading) {
                            Text(entry.track.displayTitle).lineLimit(1)
                            Text(entry.track.displayArtist).font(.caption).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                        }
                    }
                    .foregroundStyle(.white)
                    .listRowBackground(Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if let i = player.queue.firstIndex(of: entry) { player.play(entryAt: i) }
                    }
                }
                .onDelete { player.removeFromUpNext(at: $0) }
                .onMove { player.moveUpNext(from: $0, to: $1) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.editMode, .constant(.active))
        }
    }
}
