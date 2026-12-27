import CoreSpotlight
import SwiftUI

/// The screens in the Mac and iPad sidebar.
enum AppSection: String, CaseIterable, Identifiable {
    case recent, search
    case artists, albums, songs, genres, hiRes, folders
    case favourites, playlists
    case settings

    var id: String { rawValue }

    static let library: [AppSection] = [.artists, .albums, .songs, .genres, .hiRes, .folders]
    static let yourMusic: [AppSection] = [.favourites, .playlists]
    /// Also in the tab bar, when an iPad shows one instead of the sidebar. The rest is listed in Library there.
    static let alwaysVisible: [AppSection] = [.recent, .search, .settings]

    var title: String {
        switch self {
        case .recent: return "Recently Added"
        case .search: return "Search"
        case .artists: return "Artists"
        case .albums: return "Albums"
        case .songs: return "Songs"
        case .genres: return "Genres"
        case .hiRes: return "Hi-Res & DSD"
        case .folders: return "Folders"
        case .favourites: return "Favourites"
        case .playlists: return "Playlists"
        case .settings: return "Settings"
        }
    }

    var icon: String {
        switch self {
        case .recent: return "clock"
        case .search: return "magnifyingglass"
        case .artists: return "music.microphone"
        case .albums: return "square.stack"
        case .songs: return "music.note"
        case .genres: return "guitars"
        case .hiRes: return "waveform"
        case .folders: return "folder"
        case .favourites: return "heart"
        case .playlists: return "music.note.list"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct RootView: View {
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(PlayerController.self) private var player
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(PlaylistStore.self) private var playlists
    @State private var showNowPlaying = false
    @State private var showCompanionMirror = false
    @State private var showEqualizer = false
    @State private var showQuickEQ = false
    @State private var dismissedMirrorTrackHash: String?
    @State private var tab = ProcessInfo.processInfo.arguments.contains("--open-settings") ? 2 : 0
    @State private var section: AppSection = ProcessInfo.processInfo.arguments.contains("--open-settings") ? .settings : .recent
    /// iPhone Library tab, and each sidebar screen: so a Spotlight result can open an album there.
    @State private var libraryPath = NavigationPath()
    @State private var paths: [AppSection: NavigationPath] = [:]
    /// The cover grows out of the mini player or the dock into Now Playing (not with Reduce Motion).
    @Namespace private var nowPlayingZoom
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Mac, and an iPad window wide enough for the sidebar: the player sits in a bar under everything.
    private var isDocked: Bool { CompanionSyncService.isReceiverDevice && widthClass == .regular }
    private var playsLocalSong: Bool { 
        player.showsOwnSong(remoteActive: CompanionSyncService.shared.remoteSnapshot != nil)
    }

    private func evaluateAutoOpenMirror() {
        guard CompanionSyncService.isReceiverDevice else { return }
        let companion = CompanionSyncService.shared
        if let snap = companion.remoteSnapshot {
            if (snap.isPlaying || snap.isDirectHiResStream)
                && settings.autoOpenMacMirror
                && !showNowPlaying
                && !showCompanionMirror
                && dismissedMirrorTrackHash != snap.trackHash {
                showCompanionMirror = true
            }
        } else {
            dismissedMirrorTrackHash = nil
        }
    }

    /// Cmd+L and Cmd+E while the library is in front. An open player or mirror answers them itself.
    private func openRequestedPanel() {
        guard let panel = PlayerPanelRequest.shared.pending, !showNowPlaying, !showCompanionMirror else { return }
        guard !showEqualizer else {
            PlayerPanelRequest.shared.pending = nil
            return
        }
        switch panel {
        case .lyrics where playsLocalSong, .queue where playsLocalSong:
            showNowPlaying = true  // it takes the request over when it appears
        case .queue:
            PlayerPanelRequest.shared.pending = nil
        case .lyrics:
            PlayerPanelRequest.shared.pending = nil
            if CompanionSyncService.shared.remoteSnapshot != nil { showCompanionMirror = true }
        case .equalizer:
            PlayerPanelRequest.shared.pending = nil
            if isDocked && (playsLocalSong || CompanionSyncService.shared.remoteSnapshot == nil) {
                showQuickEQ.toggle()
            } else {
                showEqualizer = true
            }
        }
    }

    // MARK: Layouts

    @ViewBuilder
    private var mainLayout: some View {
        if CompanionSyncService.isReceiverDevice {
            VStack(spacing: 0) {
                sidebarTabs
                if isDocked { dock }
            }
        } else {
            phoneTabs
        }
    }

    /// iPhone on iOS 26.1 and later: the mini player sits in the tab bar's accessory and the bar shrinks while a list
    /// scrolls down. Earlier systems keep the floating mini player above the tab bar.
    private var usesBarAccessory: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        if #available(iOS 26.1, *) { return true }
        return false
        #endif
    }

    /// Something to show in the bar: this phone's own song, or a song another device is playing.
    private var hasMiniPlayer: Bool {
        let remote = CompanionSyncService.shared.remoteSnapshot != nil
        return player.showsOwnSong(remoteActive: remote) || remote
    }

    @ViewBuilder
    private var phoneTabs: some View {
        #if targetEnvironment(macCatalyst)
        phoneTabView(insetBar: true)
        #else
        if #available(iOS 26.1, *) {
            phoneTabView(insetBar: false)
                .tabBarMinimizeBehavior(.onScrollDown)
                // Off with nothing loaded: no empty bar.
                .tabViewBottomAccessory(isEnabled: hasMiniPlayer) {
                    BarAccessoryPlayer(show: $showNowPlaying, showMirror: $showCompanionMirror)
                        .environment(\.nowPlayingZoomID, "accessory")
                }
        } else {
            phoneTabView(insetBar: true)
        }
        #endif
    }

    private func phoneTabView(insetBar: Bool) -> some View {
        TabView(selection: $tab) {
            NavigationStack(path: $libraryPath) { LibraryView().hidesBarUnderPlayer() }
                .miniPlayerInset(show: $showNowPlaying, showMirror: $showCompanionMirror, showsBar: insetBar, zoomID: "tab-0")
                .tabItem { Label("Library", systemImage: "square.stack.fill") }
                .tag(0)
            NavigationStack { SearchView().hidesBarUnderPlayer() }
                .miniPlayerInset(show: $showNowPlaying, showMirror: $showCompanionMirror, showsBar: insetBar, zoomID: "tab-1")
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
                .tag(1)
            NavigationStack { SettingsView().hidesBarUnderPlayer() }
                .miniPlayerInset(show: $showNowPlaying, showMirror: $showCompanionMirror, showsBar: insetBar, zoomID: "tab-2")
                .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
                .tag(2)
        }
    }

    /// The one bar on screen that Now Playing grows out of.
    private var zoomSourceID: String {
        if isDocked { return "dock" }
        if CompanionSyncService.isReceiverDevice { return "tab-" + section.rawValue }
        return usesBarAccessory ? "accessory" : "tab-\(tab)"
    }

    private var sidebarTabs: some View {
        TabView(selection: $section) {
            Tab(isDocked ? AppSection.recent.title : "Library",
                systemImage: isDocked ? AppSection.recent.icon : "square.stack.fill", value: AppSection.recent) {
                screen(.recent)
            }
            Tab(AppSection.search.title, systemImage: AppSection.search.icon, value: AppSection.search) {
                screen(.search)
            }
            TabSection("Library") {
                ForEach(AppSection.library) { item in
                    Tab(item.title, systemImage: item.icon, value: item) { screen(item) }
                        .defaultVisibility(.hidden, for: .tabBar)
                }
            }
            TabSection("Your Music") {
                ForEach(AppSection.yourMusic) { item in
                    Tab(item.title, systemImage: item.icon, value: item) { screen(item) }
                        .defaultVisibility(.hidden, for: .tabBar)
                }
            }
            Tab(AppSection.settings.title, systemImage: AppSection.settings.icon, value: AppSection.settings) {
                screen(.settings)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .defaultAdaptableTabBarPlacement(.sidebar)
    }

    private func path(_ item: AppSection) -> Binding<NavigationPath> {
        Binding(get: { paths[item] ?? NavigationPath() }, set: { paths[item] = $0 })
    }

    /// A song found in Spotlight plays its album from that song; an album opens in Albums (Library on iPhone).
    private func open(spotlight activity: NSUserActivity) {
        guard let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              let found = QuickPlay.found(id, library: library) else { return }
        switch found {
        case .song(let album, let index):
            player.play(album.tracks, startAt: index)
        case .album(let album):
            showNowPlaying = false
            showCompanionMirror = false
            if CompanionSyncService.isReceiverDevice {
                section = .albums
                paths[.albums] = NavigationPath([album])
            } else {
                tab = 0
                libraryPath = NavigationPath([album])
            }
        }
    }

    private func screen(_ item: AppSection) -> some View {
        NavigationStack(path: path(item)) {
            Group {
                switch item {
                case .recent: LibraryView()
                case .search: SearchView()
                case .artists: ArtistsView().musicDestinations()
                case .albums: AlbumsView().musicDestinations()
                case .songs: SongsView()
                case .genres: GenresView().musicDestinations()
                case .hiRes: SongsView(hiResOnly: true)
                case .folders: FolderBrowserView(relativePath: "")
                case .favourites: SmartListView(kind: .favourites)
                case .playlists: PlaylistsView()
                case .settings: SettingsView()
                }
            }
            .hidesBarUnderPlayer()
        }
        .miniPlayerInset(show: $showNowPlaying, showMirror: $showCompanionMirror, showsBar: !isDocked,
                         zoomID: "tab-" + item.rawValue)
    }

    @ViewBuilder
    private var dock: some View {
        dockBar.environment(\.nowPlayingZoomID, "dock")
    }

    @ViewBuilder
    private var dockBar: some View {
        if playsLocalSong {
            DockedPlayerBar(showQuickEQ: $showQuickEQ, onOpen: { showNowPlaying = true },
                            onAllEQSettings: openFullEqualizer)
        } else if let remote = CompanionSyncService.shared.remoteSnapshot {
            CompanionMiniMirrorBar(snapshot: remote, docked: true) { showCompanionMirror = true }
        } else {
            // Nothing playing yet: the same bar, quiet, so the window keeps its layout when the first song starts.
            DockedPlayerBar(showQuickEQ: $showQuickEQ, idle: true, onOpen: {}, onAllEQSettings: openFullEqualizer)
        }
    }

    /// The quick EQ has closed: the full Equalizer opens, unless Now Playing or the mirror is in front by now.
    private func openFullEqualizer() {
        guard !showNowPlaying, !showCompanionMirror else { return }
        showEqualizer = true
    }

    var body: some View {
        let storageHealth = StorageHealthMonitor.shared
        let companion = CompanionSyncService.shared
        mainLayout
        .environment(\.nowPlayingZoom, reduceMotion ? nil : nowPlayingZoom)
        .tint(Theme.accent)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let writeErr = storageHealth.lastWriteError {
                HStack(spacing: 10) {
                    Image(systemName: "externaldrive.badge.exclamationmark")
                        .foregroundStyle(.orange)
                    Text(writeErr)
                        .font(.caption.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Dismiss") { storageHealth.clear() }
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: 36)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial)
            }
        }
        .overlay { BitPerfectBanner() }
        .modifier(NewPlaylistPrompt(enabled: !showNowPlaying && !showCompanionMirror))
        .modifier(TrackDetailsPresenter(enabled: !showNowPlaying && !showCompanionMirror))
        .fullScreenCover(isPresented: $showNowPlaying) {
            NowPlayingView()
                .overlay { BitPerfectBanner() }
                .modifier(ZoomFromBar(namespace: reduceMotion ? nil : nowPlayingZoom, sourceID: zoomSourceID))
                .environment(player)
                .environment(settings)
                .environment(library)
                .environment(playlists)
        }
        .fullScreenCover(isPresented: $showCompanionMirror) {
            CompanionMirrorView()
                .overlay { BitPerfectBanner() }
                .modifier(ZoomFromBar(namespace: reduceMotion ? nil : nowPlayingZoom, sourceID: zoomSourceID))
                .environment(player)
                .environment(settings)
                .environment(library)
                .environment(playlists)
        }
        .sheet(isPresented: $showEqualizer) {
            EqualizerSheet()
                .environment(player)
                .environment(settings)
        }
        .onChange(of: PlayerPanelRequest.shared.pending) { openRequestedPanel() }
        .onContinueUserActivity(CSSearchableItemActionType, perform: open(spotlight:))
        .onChange(of: playlists.playlists.map(\.name)) { HiResShortcuts.updateAppShortcutParameters() }
        .onChange(of: companion.remoteSnapshot?.trackHash) { _, _ in
            evaluateAutoOpenMirror()
        }
        .onChange(of: companion.remoteSnapshot?.isPlaying) { _, _ in
            evaluateAutoOpenMirror()
        }
        .onChange(of: companion.remoteSnapshot?.isDirectHiResStream) { _, _ in
            evaluateAutoOpenMirror()
        }
        .onChange(of: showCompanionMirror) { wasOpen, isOpen in
            if wasOpen && !isOpen {
                dismissedMirrorTrackHash = companion.remoteSnapshot?.trackHash
            }
        }
        .onChange(of: companion.requestMirrorOpenToken) { _, _ in
            dismissedMirrorTrackHash = nil
            showCompanionMirror = true
        }
        .alert(player.lastErrorIsOutputRouteIssue ? "Audio output interrupted" : "Playback problem", isPresented: Binding(
            get: { player.errorMessage != nil },
            set: { if !$0 { player.errorMessage = nil; player.lastErrorIsOutputRouteIssue = false } }
        )) {
            Button(player.lastErrorIsOutputRouteIssue ? "Retry Playback" : "Retry Track") {
                player.retryCurrentTrack()
            }
            if !player.lastErrorIsOutputRouteIssue {
                Button("Rescan Library") {
                    player.errorMessage = nil
                    player.lastErrorIsOutputRouteIssue = false
                    library.rescan()
                }
            }
            Button("Dismiss", role: .cancel) {
                player.errorMessage = nil
                player.lastErrorIsOutputRouteIssue = false
            }
        } message: {
            Text(player.errorMessage ?? "")
        }
    }
}

private struct MiniPlayerInset: ViewModifier {
    @Environment(PlayerController.self) private var player
    @Binding var show: Bool
    @Binding var showMirror: Bool
    let showsBar: Bool
    let zoomID: String

    func body(content: Content) -> some View {
        let companion = CompanionSyncService.shared
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if !showsBar {
                EmptyView()
            } else if player.showsOwnSong(remoteActive: companion.remoteSnapshot != nil) {
                MiniPlayerView { show = true }
                    .environment(\.nowPlayingZoomID, zoomID)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let remote = companion.remoteSnapshot {
                CompanionMiniMirrorBar(snapshot: remote) {
                    showMirror = true
                }
                .environment(\.nowPlayingZoomID, zoomID)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        #if targetEnvironment(macCatalyst)
        // On a Mac the tab bar sits in the window's title bar, where it would stay visible over the open player.
        .toolbar(show || showMirror ? .hidden : .automatic, for: .tabBar)
        .environment(\.playerCoversWindow, show || showMirror)
        #endif
    }
}

extension EnvironmentValues {
    /// True on a Mac while Now Playing or the mirror covers the window.
    @Entry var playerCoversWindow = false
    /// Where Now Playing's zoom starts: nil with Reduce Motion (it then opens as before).
    @Entry var nowPlayingZoom: Namespace.ID? = nil
    /// Which bar this is ("dock", "accessory", "tab-…"), so only the one on screen is the zoom's start.
    @Entry var nowPlayingZoomID = ""
}

/// The cover in a mini player or the dock: Now Playing grows out of it.
private struct ZoomSource: ViewModifier {
    @Environment(\.nowPlayingZoom) private var namespace
    @Environment(\.nowPlayingZoomID) private var id

    func body(content: Content) -> some View {
        if let namespace, !id.isEmpty {
            content.matchedTransitionSource(id: id, in: namespace)
        } else {
            content
        }
    }
}

/// Now Playing zooms in from the bar it was opened from. Without a namespace (Reduce Motion) it opens as before.
private struct ZoomFromBar: ViewModifier {
    let namespace: Namespace.ID?
    let sourceID: String

    func body(content: Content) -> some View {
        if let namespace {
            content.navigationTransition(.zoom(sourceID: sourceID, in: namespace))
        } else {
            content
        }
    }
}

#if !targetEnvironment(macCatalyst)
/// iPhone, iOS 26.1 and later: the mini player in the tab bar's accessory. Smaller when the bar shrinks into one line.
@available(iOS 26.1, *)
private struct BarAccessoryPlayer: View {
    @Environment(PlayerController.self) private var player
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Binding var show: Bool
    @Binding var showMirror: Bool

    var body: some View {
        let companion = CompanionSyncService.shared
        if player.showsOwnSong(remoteActive: companion.remoteSnapshot != nil) {
            MiniPlayerView(style: placement == .inline ? .inline : .accessory) { show = true }
        } else if let remote = companion.remoteSnapshot {
            CompanionMiniMirrorBar(snapshot: remote, inAccessory: true) { showMirror = true }
        }
    }
}
#endif

/// On a Mac a pushed screen's Back button and search field sit in the window's title bar,
/// where they would stay visible and clickable over the open player.
private struct HidesBarUnderPlayer: ViewModifier {
    @Environment(\.playerCoversWindow) private var covered

    func body(content: Content) -> some View {
        content.toolbar(covered ? .hidden : .automatic, for: .navigationBar)
    }
}

extension View {
    /// Hides the navigation bar on a Mac while the player covers the window; does nothing on iPhone and iPad.
    @ViewBuilder
    func hidesBarUnderPlayer() -> some View {
        #if targetEnvironment(macCatalyst)
        modifier(HidesBarUnderPlayer())
        #else
        self
        #endif
    }

    /// `showsBar` is false where the docked player or the tab bar's accessory is on screen already.
    func miniPlayerInset(show: Binding<Bool>, showMirror: Binding<Bool>, showsBar: Bool = true, zoomID: String) -> some View {
        modifier(MiniPlayerInset(show: show, showMirror: showMirror, showsBar: showsBar, zoomID: zoomID))
    }
}

/// Background of the bar under the sidebar and the library: the system glass on iOS and macOS 26 and later,
/// the plain bar before that and with Reduce Transparency.
private struct DockBackground: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            content.glassEffect(.regular, in: .rect)
        } else {
            content
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
        }
    }
}

/// Mac and iPad: the player at the bottom of the window. Click the cover or title for the full player.
/// `idle`: nothing is playing yet; the bar stays (same layout) with the song controls turned off.
struct DockedPlayerBar: View {
    @Environment(PlayerController.self) private var player
    @Environment(AppSettings.self) private var settings
    @Binding var showQuickEQ: Bool
    var idle = false
    var onOpen: () -> Void
    /// Called once the quick EQ has closed after its "All EQ Settings" button, so the full Equalizer can open.
    var onAllEQSettings: () -> Void
    @State private var showSignalPath = false
    @State private var heartTaps = 0
    /// "All EQ Settings" was tapped: the full Equalizer opens when the quick EQ is really gone.
    @State private var opensFullEQ = false

    var body: some View {
        let track = idle ? nil : player.current?.track
        if idle || track != nil {
            HStack(spacing: 20) {
                Group {
                    if let track { song(track) } else { nothingPlaying }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(spacing: 0) {
                    transport
                    DockScrubber()
                }
                .disabled(track == nil)
                .frame(minWidth: 260, maxWidth: 460)
                .layoutPriority(1)
                tools(hasSong: track != nil)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .macFlatControls()
            .foregroundStyle(.primary)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .modifier(DockBackground())
            .sheet(isPresented: $showSignalPath) {
                OutputInfoView()
                    .environment(player)
                    .environment(settings)
                    .presentationDetents([.medium, .large])
            }
        }
    }

    /// The idle left side: a stand-in cover and "Nothing Playing"; it doesn't open the player.
    private var nothingPlaying: some View {
        HStack(spacing: 12) {
            ArtworkView(key: nil, size: 52, cornerRadius: 6)
            Text("Nothing Playing")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            button("heart", "Add to Favourites") {}
                .disabled(true)
        }
        .accessibilityElement(children: .contain)
    }

    private func song(_ track: Track) -> some View {
        let isFavourite = FavouritesStore.shared.contains(track)
        return HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    ArtworkView(key: track.artworkKey, size: 52, cornerRadius: 6, title: track.displayAlbum)
                        .modifier(ZoomSource())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.displayTitle)
                            .font(.subheadline.weight(.semibold))
                        Text(track.displayArtist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if !player.status.summary.isEmpty {
                            Text(player.status.summary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open player, \(track.displayTitle), \(track.displayArtist)")
            .help("Open the full player")
            button(isFavourite ? "heart.fill" : "heart", isFavourite ? "Remove from Favourites" : "Add to Favourites",
                   active: isFavourite) {
                heartTaps += 1
                FavouritesStore.shared.toggle(track)
            }
            .tapBounce(heartTaps)
        }
    }

    private var transport: some View {
        HStack(spacing: 10) {
            button("shuffle", "Shuffle", active: settings.shuffle) { player.toggleShuffle() }
            button("backward.fill", "Previous Track", strong: true) { player.previous() }
            Button { player.togglePlayPause() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .symbolSwap()
                    .font(.title)
                    .frame(width: 48, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            .help(player.isPlaying ? "Pause" : "Play")
            button("forward.fill", "Next Track", strong: true) { player.next() }
            button(settings.repeatMode == .one ? "repeat.1" : "repeat", "Repeat", active: settings.repeatMode != .off) {
                player.cycleRepeat()
            }
        }
    }

    private func tools(hasSong: Bool) -> some View {
        HStack(spacing: 2) {
            button("quote.bubble", "Lyrics") { PlayerPanelRequest.shared.pending = .lyrics }
                .disabled(!hasSong)
            button("slider.vertical.3", "Equalizer", active: settings.activeEQEnabled) { showQuickEQ.toggle() }
                .popover(isPresented: $showQuickEQ, arrowEdge: .bottom) {
                    QuickEQPanel(onMore: {
                        opensFullEQ = true
                        showQuickEQ = false
                    })
                        .frame(width: 340)
                        .onDisappear {
                            guard opensFullEQ else { return }
                            opensFullEQ = false
                            onAllEQSettings()
                        }
                        .environment(player)
                        .environment(settings)
                }
            button("waveform.badge.magnifyingglass", "Signal Path") { showSignalPath = true }
            button("list.bullet", "Queue") { PlayerPanelRequest.shared.pending = .queue }
                .disabled(!hasSong)
        }
    }

    private func button(_ icon: String, _ label: String, active: Bool = false, strong: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .symbolSwap()
                .font(strong ? .title3 : .body)
                .foregroundStyle(active ? AnyShapeStyle(Theme.accent) : (strong ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)))
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .help(label)
    }
}

/// On its own, so only this line redraws while the song plays.
private struct DockScrubber: View {
    @Environment(PlayerController.self) private var player
    @State private var value: Double = 0
    @State private var isDragging = false

    var body: some View {
        HStack(spacing: 10) {
            Text(formatTime(value))
            Slider(value: $value, in: 0...max(1, player.duration), onEditingChanged: { editing in
                isDragging = editing
                player.setScrubbing(editing)
                if !editing { player.seek(to: value) }
            })
            .controlSize(.mini)
            .accessibilityLabel("Position")
            Text("-" + formatTime(max(0, player.duration - value)))
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .onAppear { value = player.position }
        .onChange(of: player.position) {
            if !isDragging { value = player.position }
        }
    }
}

struct MiniPlayerView: View {
    @Environment(PlayerController.self) private var player
    @Environment(AppSettings.self) private var settings
    @State private var showHiResSyncSheet = false
    /// `floating`: its own card above the tab bar. `accessory`: inside the tab bar's accessory (iOS 26.1 and later),
    /// which draws the glass. `inline`: the same, while the bar is shrunk into one line: cover, title and Play only.
    var style: Style = .floating
    var onOpen: () -> Void

    enum Style {
        case floating, accessory, inline
    }

    private var inBar: Bool { style != .floating }

    var body: some View {
        Group {
            if let track = player.current?.track {
                let companion = CompanionSyncService.shared
                let isAllSynced = player.isDirectMacOutput && companion.activeDirectPeerIDs.count >= 2
                HStack(spacing: inBar ? 8 : 10) {
                    ArtworkView(key: track.artworkKey, size: style == .inline ? 26 : (inBar ? 34 : 44),
                                cornerRadius: inBar ? 5 : 6, title: track.displayAlbum)
                        .modifier(ZoomSource())
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if style == .inline {
                            EmptyView()
                        } else if player.isDirectMacOutput {
                            let sub = player.directMacRouteSummary.isEmpty
                                ? "Hi-Res Direct → \(companion.activeDirectPeerName ?? "Device")"
                                : player.directMacRouteSummary
                            Label(sub, systemImage: isAllSynced ? "hifispeaker.2.fill" : "bolt.horizontal.fill")
                                .font(.caption)
                                .foregroundStyle(Theme.accent)
                                .lineLimit(1)
                        } else {
                            Text(player.status.summary.isEmpty ? track.displayArtist : player.status.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    #if !targetEnvironment(macCatalyst)
                    if !CompanionSyncService.isReceiverDevice && style != .inline {
                        let syncIcon: String = {
                            if isAllSynced { return "hifispeaker.2.fill" }
                            if player.isDirectMacOutput { return "bolt.horizontal.fill" }
                            if !companion.connectedReceivers.isEmpty { return "hifispeaker.2.fill" }
                            return "hifispeaker.2"
                        }()
                        let syncTint: Color = {
                            if player.isDirectMacOutput { return Theme.accent }
                            if !companion.connectedReceivers.isEmpty { return .secondary }
                            return .secondary.opacity(0.75)
                        }()
                        Button {
                            showHiResSyncSheet = true
                        } label: {
                            Image(systemName: syncIcon)
                                .symbolSwap()
                                .font(.body.weight(.semibold))
                                .foregroundStyle(syncTint)
                                .frame(width: 40, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Hi-Res Sync Controls")
                    }
                    if style != .inline {
                        RoutePickerButton(tint: UIColor.secondaryLabel)
                            .frame(width: 40, height: 44)
                            .accessibilityLabel("AirPlay Speakers")
                    }
                    #endif
                    Button { player.togglePlayPause() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .symbolSwap()
                            .font(inBar ? .title3 : .title2)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                    if style != .inline {
                        Button { player.next() } label: {
                            Image(systemName: "forward.fill")
                                .font(inBar ? .body : .title3)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Next Track")
                    }
                }
                .macFlatControls()
                // The bar can't grow in height, so past this size the buttons would run into each other and the title
                // would lose its place. Now Playing shows the song at the full text size.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(.primary)
                .padding(.horizontal, inBar ? 12 : 10)
                .padding(.vertical, inBar ? 0 : 8)
                .modifier(MiniCardBackground(floating: !inBar))
                .contentShape(Rectangle())
                .onTapGesture(perform: onOpen)
                .accessibilityAction(named: "Open Player", onOpen)
            }
        }
        .sheet(isPresented: $showHiResSyncSheet) {
            HiResSyncSheet()
                .environment(player)
                .environment(settings)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}

/// The floating mini player's own card. In the tab bar's accessory the system draws the glass.
private struct MiniCardBackground: ViewModifier {
    let floating: Bool

    func body(content: Content) -> some View {
        if floating {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        } else {
            content
        }
    }
}

// MARK: - Live iPhone <-> Mac Companion Mirror Views

struct CompanionMiniMirrorBar: View {
    let snapshot: CompanionNowPlayingSnapshot
    /// Full width under the sidebar and library, instead of a floating card.
    var docked = false
    /// In the tab bar's accessory (iPhone, iOS 26.1 and later), which draws its own glass.
    var inAccessory = false
    var onExpand: () -> Void

    var body: some View {
        let companion = CompanionSyncService.shared
        HStack(spacing: 10) {
            companionArtwork(size: 44, cornerRadius: 6, image: companion.remoteArtworkImage, data: snapshot.artworkJPEG)
                // The mirror grows out of this cover, as Now Playing does from the player's.
                .modifier(ZoomSource())
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Image(systemName: snapshot.isDirectHiResStream ? "bolt.horizontal.fill" : "iphone.radiowaves.left.and.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(snapshot.isDirectHiResStream ? Color.green : Theme.accent)
                    Text(snapshot.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                Text(companion.isReceivingDirectStream
                     ? "Buffering lossless stream (\(Int(companion.directTransferProgress * 100))%)…"
                     : "\(snapshot.deviceName) · \(snapshot.routeSummary)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                companion.triggerPlayPauseFromMac()
            } label: {
                Image(systemName: snapshot.isPlaying ? "pause.fill" : "play.fill")
                    .symbolSwap()
                    .font(.title2)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(snapshot.isPlaying ? "Pause" : "Play")

            Button {
                companion.sendRemoteCommand(.nextTrack)
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next Track")

            Button(action: onExpand) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Expand Full-Window Mirror")
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, docked ? 20 : (inAccessory ? 12 : 10))
        .padding(.vertical, inAccessory ? 0 : 8)
        .modifier(MiniBarBackground(docked: docked, plain: inAccessory))
        .contentShape(Rectangle())
        .onTapGesture(perform: onExpand)
    }

    private struct MiniBarBackground: ViewModifier {
        let docked: Bool
        let plain: Bool

        func body(content: Content) -> some View {
            if plain {
                content
            } else if docked {
                content.modifier(DockBackground())
            } else {
                content
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
            }
        }
    }

    @ViewBuilder
    private func companionArtwork(size: CGFloat, cornerRadius: CGFloat, image: UIImage?, data: Data?) -> some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else if let data, let uiImg = UIImage(data: data) {
            Image(uiImage: uiImg)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            ArtworkView(key: nil, size: size, cornerRadius: cornerRadius, title: snapshot.album)
        }
    }
}

private struct CompanionLeafScrubberView: View {
    let snapshot: CompanionNowPlayingSnapshot
    @State private var dragPosition: Double = 0
    @State private var isDragging = false

    var body: some View {
        if snapshot.isPlaying && !isDragging {
            TimelineView(.periodic(from: .now, by: 0.25)) { context in
                let livePos = snapshot.interpolatedPosition(at: context.date.timeIntervalSince1970)
                scrubberContent(currentPos: livePos)
            }
        } else {
            let staticPos = isDragging ? dragPosition : snapshot.interpolatedPosition()
            scrubberContent(currentPos: staticPos)
        }
    }

    private func scrubberContent(currentPos: Double) -> some View {
        let maxDur = max(1, snapshot.duration)
        return VStack(spacing: 6) {
            Slider(
                value: Binding(
                    get: { isDragging ? dragPosition : min(currentPos, maxDur) },
                    set: { dragPosition = $0 }
                ),
                in: 0...maxDur,
                onEditingChanged: { editing in
                    if editing {
                        dragPosition = currentPos
                        isDragging = true
                    } else {
                        isDragging = false
                        CompanionSyncService.shared.triggerSeekFromMac(dragPosition)
                    }
                }
            )
            .tint(.white.opacity(0.92))

            HStack {
                Text(formatTime(isDragging ? dragPosition : currentPos))
                Spacer()
                Text(snapshot.qualityLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(.white.opacity(0.16)))
                Spacer()
                Text("-" + formatTime(max(0, maxDur - (isDragging ? dragPosition : currentPos))))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.75))
        }
    }
}

private struct CompanionLyricsPane: View {
    /// The line being sung is this much larger (26 pt from 22 pt).
    private static let activeScale: CGFloat = 26.0 / 22.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let snapshot: CompanionNowPlayingSnapshot
    /// Lyrics chosen with Search on this Mac or iPad. They stay here and come before the iPhone's.
    @State private var picked: CompanionLyricsPayload?
    @State private var reloadToken = 0
    @State private var showSearch = false

    private var song: Track { OnlineLyrics.mirroredSong(title: snapshot.title, artist: snapshot.artist, album: snapshot.album, duration: snapshot.duration) }

    var body: some View {
        panel
            .task(id: "\(snapshot.trackHash)|\(reloadToken)") {
                picked = LyricsLoader.loadPicked(for: song).map { CompanionLyricsPayload(lyrics: $0) }
            }
            .sheet(isPresented: $showSearch) {
                LyricsSearchView(track: song) { reloadToken += 1 }
            }
    }

    private func sourceNote(_ lyrics: CompanionLyricsPayload) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Lyrics · \(lyrics.source)")
                .foregroundStyle(.white.opacity(0.45))
            HStack(spacing: 16) {
                Button("Wrong lyrics? Search…") { showSearch = true }
                if picked != nil {
                    Button("Use the iPhone's Lyrics") {
                        OnlineLyrics.forget(song)
                        reloadToken += 1
                    }
                }
            }
            .fontWeight(.semibold)
            .foregroundStyle(.white.opacity(0.7))
            .buttonStyle(.plain)
        }
        .font(.caption)
        .padding(.top, 12)
    }

    @ViewBuilder
    private var panel: some View {
        if let lyrics = picked ?? snapshot.lyrics, !lyrics.lines.isEmpty {
            if lyrics.isSynced && snapshot.isPlaying {
                TimelineView(.periodic(from: .now, by: 0.25)) { context in
                    let pos = snapshot.interpolatedPosition(at: context.date.timeIntervalSince1970)
                    syncedScroll(lyrics: lyrics, activeID: lyrics.activeLine(at: pos + 0.2))
                }
            } else if lyrics.isSynced {
                let pos = snapshot.interpolatedPosition()
                syncedScroll(lyrics: lyrics, activeID: lyrics.activeLine(at: pos + 0.2))
            } else {
                plainScroll(lyrics: lyrics)
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "quote.bubble")
                    .font(.system(size: 36))
                    .foregroundStyle(.white.opacity(0.45))
                Text("No Lyrics Available")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.85))
                Text("The iPhone sent none for this song. You can search for them here.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.60))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                Button { showSearch = true } label: {
                    Label("Search Lyrics Online…", systemImage: "magnifyingglass")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func syncedScroll(lyrics: CompanionLyricsPayload, activeID: Int?) -> some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(lyrics.lines) { line in
                        let isActive = line.id == activeID
                        Button {
                            if let time = line.time {
                                CompanionSyncService.shared.triggerSeekFromMac(time)
                            }
                        } label: {
                            // One font size for every line, so a line never wraps differently when it turns
                            // active. It grows by scaling from its leading edge instead; every line is laid out
                            // narrow enough that the grown one still fits (long Burmese lines aren't cut).
                            Text(line.text.isEmpty ? "♪" : line.text)
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(isActive ? Color.white : Color.white.opacity(0.5))
                                .multilineTextAlignment(.leading)
                                .containerRelativeFrame(.horizontal, alignment: .leading) { width, _ in
                                    max(0, (width - 24) / Self.activeScale)
                                }
                                .scaleEffect(isActive ? Self.activeScale : 1, anchor: .leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(line.id)
                    }
                    sourceNote(lyrics)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 90)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: activeID)
            }
            .lyricsEdgeFade(48)
            .onAppear {
                if let activeID { proxy.scrollTo(activeID, anchor: .center) }
            }
            .onChange(of: activeID) { _, line in
                guard let line else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.4)) {
                    proxy.scrollTo(line, anchor: .center)
                }
            }
        }
    }

    private func plainScroll(lyrics: CompanionLyricsPayload) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(lyrics.lines) { line in
                    Text(line.text.isEmpty ? " " : line.text)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.86))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                sourceNote(lyrics)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 32)
        }
        .lyricsEdgeFade(32)
    }
}

struct CompanionMirrorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerController.self) private var player
    @State private var showLyricsPane = true
    @State private var showSyncSheet = false
    @State private var showOutputInfo = false
    @State private var showEqualizer = false

    var body: some View {
        let companion = CompanionSyncService.shared
        GeometryReader { geo in
            Group {
                if let snap = companion.remoteSnapshot {
                    let wide = geo.size.width >= 720
                    VStack(spacing: 0) {
                        topBar(snapshot: snap, companion: companion)
                            .padding(.horizontal, wide ? 32 : 20)
                            .padding(.top, 18)
                            .padding(.bottom, 10)

                        if wide && showLyricsPane {
                            let leftWidth = min(430, max(300, geo.size.width * 0.44))
                            let artSize = max(160, min(310, geo.size.height * 0.36, leftWidth - 20))
                            HStack(spacing: 36) {
                                mirrorStageColumn(snapshot: snap, companion: companion, artSize: artSize, compact: geo.size.height < 640)
                                    .frame(width: leftWidth)
                                CompanionLyricsPane(snapshot: snap)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            .padding(.horizontal, 36)
                            .padding(.bottom, 24)
                            .frame(maxHeight: .infinity)
                        } else if wide {
                            let artSize = max(180, min(360, geo.size.height * 0.42))
                            mirrorStageColumn(snapshot: snap, companion: companion, artSize: artSize, compact: geo.size.height < 640)
                                .frame(maxWidth: 480)
                                .padding(.horizontal, 36)
                                .padding(.bottom, 24)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            compactLayout(snapshot: snap, companion: companion, size: geo.size)
                                .padding(.horizontal, 20)
                                .padding(.bottom, 20)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .background {
                        ambientBackground(snapshot: snap, image: companion.remoteArtworkImage, size: geo.size)
                    }
                } else {
                    ZStack {
                        Color.black.ignoresSafeArea()
                        VStack(spacing: 20) {
                            topBarEmpty()
                            Spacer()
                            ContentUnavailableView(
                                "iPhone Stopped Playing",
                                systemImage: "iphone.slash",
                                description: Text("Start playback on your iPhone to mirror Now Playing, lyrics, or stream lossless Hi-Res audio here on this device.")
                            )
                            Spacer()
                        }
                        .foregroundStyle(.white)
                        .padding(24)
                    }
                }
            }
        }
        .sheet(isPresented: $showSyncSheet) {
            HiResSyncSheet()
                .environment(player)
                .environment(settings)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showOutputInfo) {
            OutputInfoView()
                .environment(player)
                .environment(settings)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showEqualizer) {
            EqualizerSheet()
                .environment(player)
                .environment(settings)
        }
        .onChange(of: PlayerPanelRequest.shared.pending) { _, panel in
            guard let panel else { return }
            PlayerPanelRequest.shared.pending = nil
            guard !showSyncSheet, !showOutputInfo, !showEqualizer else { return }
            switch panel {
            case .lyrics: withAnimation(.easeInOut(duration: 0.25)) { showLyricsPane.toggle() }
            case .queue: break  // the queue is on the iPhone
            case .equalizer: showEqualizer = true
            }
        }
        .onChange(of: settings.multiRoomSyncOffsetMs) { oldVal, newVal in
            player.applyLiveSyncOffsetChange(from: oldVal, to: newVal)
        }
    }

    private func topBar(snapshot: CompanionNowPlayingSnapshot, companion: CompanionSyncService) -> some View {
        let isDirectHere = player.isPlayingDirectRemote || companion.isReceivingDirectStream
        let isMultiSynced = snapshot.isMultiRoom == true
        let statusText: String = {
            if isDirectHere && isMultiSynced, let allNames = snapshot.activeDirectReceiverName {
                return "Hi-Res Sync · \(allNames)"
            }
            if isDirectHere {
                return "Hi-Res Connect · Direct on \(CompanionSyncService.localDeviceName)"
            }
            if snapshot.isDirectHiResStream, let other = snapshot.activeDirectReceiverName, !other.isEmpty {
                return "Mirroring \(snapshot.deviceName) · Direct on \(other)"
            }
            return "Mirroring \(snapshot.deviceName)"
        }()
        return HStack(spacing: 12) {
            Button {
                showSyncSheet = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isDirectHere ? (isMultiSynced ? "hifispeaker.2.fill" : "bolt.horizontal.fill") : "iphone.radiowaves.left.and.right")
                        .symbolSwap()
                        .foregroundStyle(isDirectHere ? Color.green : .white)
                    Text(statusText)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .opacity(0.75)
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(minHeight: 44)
                .background(Capsule().fill(.white.opacity(0.16)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Hi-Res Sync Controls")

            Spacer(minLength: 8)

            if companion.isReceivingDirectStream {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text("Buffering \(Int(companion.directTransferProgress * 100))%")
                        .font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(minHeight: 44)
                .background(Capsule().fill(.white.opacity(0.14)))
            } else if !isDirectHere && snapshot.isDirectHiResStream {
                Button {
                    companion.sendRemoteCommand(.joinDirectHiRes)
                } label: {
                    Label("Join & Play Together", systemImage: "hifispeaker.2.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .frame(minHeight: 44)
                        .background(Capsule().fill(Theme.accent))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            } else if !isDirectHere {
                Button {
                    companion.sendRemoteCommand(.enableDirectHiRes(true))
                } label: {
                    Label("Play Hi-Res Direct", systemImage: "bolt.horizontal.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .frame(minHeight: 44)
                        .background(Capsule().fill(Theme.accent))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    companion.sendRemoteCommand(.leaveDirectHiRes)
                } label: {
                    Label(isMultiSynced ? "Stop on \(CompanionSyncService.localDeviceName)" : "Return to iPhone", systemImage: "iphone")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .frame(minHeight: 44)
                        .background(Capsule().fill(.white.opacity(0.18)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.25)) {
                    showLyricsPane.toggle()
                }
            } label: {
                Image(systemName: showLyricsPane ? "quote.bubble.fill" : "quote.bubble")
                    .symbolSwap()
                    .font(.title3)
                    .foregroundStyle(showLyricsPane ? Theme.accent : .white.opacity(0.85))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Toggle Synced Lyrics")
            .help("Lyrics")

            if isDirectHere {
                // The sound is made on this device, so its own Equalizer and output apply.
                Button { showOutputInfo = true } label: {
                    Image(systemName: "slider.vertical.3")
                        .font(.title3)
                        .foregroundStyle(settings.activeEQEnabled ? Theme.accent : .white.opacity(0.85))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Signal Path and Equalizer")
                .help("Signal Path and Equalizer")
            }

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close Mirror")
        }
    }

    private func topBarEmpty() -> some View {
        HStack {
            Button {
                showSyncSheet = true
            } label: {
                Label("Hi-Res Sync", systemImage: "hifispeaker.2")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .frame(minHeight: 44)
                    .background(Capsule().fill(.white.opacity(0.14)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Hi-Res Sync Controls")
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close Mirror")
        }
    }

    private func compactLayout(snapshot: CompanionNowPlayingSnapshot, companion: CompanionSyncService, size: CGSize) -> some View {
        VStack(spacing: 14) {
            if showLyricsPane && snapshot.lyrics != nil {
                CompanionLyricsPane(snapshot: snapshot)
                    .frame(maxHeight: .infinity)
            } else {
                Spacer(minLength: 0)
                mirrorArtwork(image: companion.remoteArtworkImage, title: snapshot.album, size: max(140, min(260, size.height * 0.34, size.width - 64)), isPlaying: snapshot.isPlaying)
                Spacer(minLength: 0)
            }
            mirrorMetadataAndControls(snapshot: snapshot, companion: companion, compact: true)
        }
    }

    private func mirrorStageColumn(snapshot: CompanionNowPlayingSnapshot, companion: CompanionSyncService, artSize: CGFloat, compact: Bool) -> some View {
        VStack(spacing: compact ? 12 : 18) {
            Spacer(minLength: 0)
            mirrorArtwork(image: companion.remoteArtworkImage, title: snapshot.album, size: artSize, isPlaying: snapshot.isPlaying)
            mirrorMetadataAndControls(snapshot: snapshot, companion: companion, compact: compact)
            Spacer(minLength: 0)
        }
    }

    private func mirrorMetadataAndControls(snapshot: CompanionNowPlayingSnapshot, companion: CompanionSyncService, compact: Bool) -> some View {
        VStack(spacing: compact ? 10 : 14) {
            VStack(spacing: 4) {
                Text(snapshot.title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text(artistAlbumLine(snapshot.artist, snapshot.album))
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.76))
                    .lineLimit(1)
            }

            HStack(spacing: 6) {
                Image(systemName: snapshot.isBitPerfect ? "checkmark.seal.fill" : (snapshot.isDirectHiResStream ? "bolt.horizontal.fill" : "waveform"))
                    .foregroundStyle(snapshot.isBitPerfect ? Color.green : (snapshot.isDirectHiResStream ? Theme.accent : .white.opacity(0.85)))
                Text(snapshot.formatDetail.isEmpty ? snapshot.routeSummary : "\(snapshot.routeSummary) · \(snapshot.formatDetail)")
                    .lineLimit(1)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(.white.opacity(0.14)))

            if companion.isReceivingDirectStream {
                ProgressView(value: companion.directTransferProgress)
                    .tint(.green)
                    .padding(.horizontal, 12)
            }

            CompanionLeafScrubberView(snapshot: snapshot)

            HStack(spacing: compact ? 14 : 20) {
                Button {
                    companion.sendRemoteCommand(.toggleShuffle)
                } label: {
                    Image(systemName: "shuffle")
                        .font(.title3)
                        .foregroundStyle(snapshot.shuffle ? Theme.accent : .white.opacity(0.72))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Shuffle")

                Button {
                    companion.sendRemoteCommand(.previousTrack)
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 26))
                        .frame(width: 50, height: 50)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous Track")

                Button {
                    companion.triggerPlayPauseFromMac()
                } label: {
                    Image(systemName: snapshot.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .symbolSwap()
                        .font(.system(size: 58))
                        .foregroundStyle(.white)
                        .frame(width: 68, height: 68)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(snapshot.isPlaying ? "Pause" : "Play")

                Button {
                    companion.sendRemoteCommand(.nextTrack)
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 26))
                        .frame(width: 50, height: 50)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next Track")

                Button {
                    companion.sendRemoteCommand(.cycleRepeat)
                } label: {
                    Image(systemName: snapshot.repeatMode == .one ? "repeat.1" : "repeat")
                        .symbolSwap()
                        .font(.title3)
                        .foregroundStyle(snapshot.repeatMode != .off ? Theme.accent : .white.opacity(0.72))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Repeat Mode")
            }
        }
    }

    @ViewBuilder
    private func mirrorArtwork(image: UIImage?, title: String, size: CGFloat, isPlaying: Bool) -> some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else {
                ArtworkView(key: nil, size: size, cornerRadius: 18, title: title)
            }
        }
        .shadow(color: .black.opacity(0.45), radius: 26, y: 12)
        .scaleEffect(isPlaying ? 1 : 0.93)
        .animation(.spring(response: 0.45, dampingFraction: 0.72), value: isPlaying)
    }

    private func ambientBackground(snapshot: CompanionNowPlayingSnapshot, image: UIImage?, size: CGSize) -> some View {
        let side = max(size.width, size.height) * 1.25
        return Color.black
            .overlay {
                if settings.colorBackground {
                    if #available(iOS 18.0, macCatalyst 18.0, *) {
                        ColorBackground(
                            artworkKey: nil,
                            isPlaying: snapshot.isPlaying,
                            artworkImage: image,
                            paletteCacheKey: snapshot.trackHash
                        )
                    } else if let image {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: side, height: side)
                            .blur(radius: 75)
                            .opacity(0.85)
                    }
                } else if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: side, height: side)
                        .blur(radius: 75)
                        .opacity(0.85)
                }
            }
            .overlay {
                LinearGradient(colors: [.black.opacity(0.26), .black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
            }
            .ignoresSafeArea()
    }
}
