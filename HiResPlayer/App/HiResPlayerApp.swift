import AppIntents
import CoreSpotlight
import SwiftUI
import UIKit

#if targetEnvironment(macCatalyst)
@MainActor
private enum MacReceiverKeepAlive {
    private static var activityToken: NSObjectProtocol?

    static func activate() {
        guard activityToken == nil else { return }
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.automaticTerminationDisabled, .suddenTerminationDisabled],
            reason: "Keep Hi-Res Connect Mac receiver alive when window is closed"
        )
    }
}

extension AppDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        MacReceiverKeepAlive.activate()
        return true
    }

    func application(
        _ application: UIApplication,
        didDiscardSceneSessions sceneSessions: Set<UISceneSession>
    ) {
        // Keep the Mac receiver process running in the background after closing the window
        // so Hi-Res Connect stays connected and ready without requiring a visible window.
        MacReceiverKeepAlive.activate()
    }
}
#endif

/// The one player, library and playlists of the app. Made once, before any window: Siri and Shortcuts can start the
/// app in the background and play at once, from the library as it was saved.
@MainActor
enum AppModel {
    static let settings = AppSettings.shared
    static let library = LibraryStore()
    static let playlists = PlaylistStore()
    static let player: PlayerController = {
        let player = PlayerController(settings: settings)
        player.rememberQueue(in: .shared, library: library)
        return player
    }()
}

/// What Siri, Shortcuts and Spotlight ask for, kept apart from App Intents so it can be tested.
@MainActor
enum QuickPlay {
    enum Outcome: Equatable {
        case playing(String)
        case nothing(String)

        var text: String {
            switch self {
            case .playing(let text), .nothing(let text): return text
            }
        }
    }

    static func favourites(library: LibraryStore, favourites: [String]) -> [Track] {
        favourites.compactMap { library.findTrack(matching: $0) }
    }

    static func playFavourites(player: PlayerController, library: LibraryStore,
                               favourites: [String] = FavouritesStore.shared.paths) -> Outcome {
        let songs = Self.favourites(library: library, favourites: favourites)
        guard !songs.isEmpty else { return .nothing("There are no songs in your Favourites yet.") }
        player.play(songs)
        return .playing("Playing your Favourites.")
    }

    static func shuffleAll(player: PlayerController, library: LibraryStore) -> Outcome {
        guard !library.tracks.isEmpty else { return .nothing("There is no music in Apex Hi-Res Player yet.") }
        player.shufflePlay(library.tracks)
        return .playing("Shuffling all your songs.")
    }

    static func playPause(player: PlayerController) -> Outcome {
        guard player.current != nil else { return .nothing("Nothing is playing. Ask to play your Favourites or a playlist.") }
        player.togglePlayPause()
        return .playing(player.isPlaying ? "Playing." : "Paused.")
    }

    static func next(player: PlayerController) -> Outcome {
        guard player.current != nil else { return .nothing("Nothing is playing.") }
        guard !player.upNext.isEmpty || player.settings.repeatMode == .all else { return .nothing("This is the last song.") }
        player.next()
        return .playing("Next song.")
    }

    static func play(_ playlist: Playlist?, player: PlayerController, library: LibraryStore) -> Outcome {
        guard let playlist else { return .nothing("That playlist isn't on this device.") }
        let songs = playlist.entries.compactMap { library.findTrack(matching: $0) }
        guard !songs.isEmpty else { return .nothing("\u{201C}\(playlist.name)\u{201D} has no songs on this device.") }
        player.play(songs)
        return .playing("Playing \u{201C}\(playlist.name)\u{201D}.")
    }

    /// A Spotlight result: a song plays its album from that song, an album opens.
    enum Found: Equatable {
        case song(Album, index: Int)
        case album(Album)
    }

    static func found(_ identifier: String, library: LibraryStore) -> Found? {
        if identifier.hasPrefix(SpotlightIndex.songPrefix) {
            let path = String(identifier.dropFirst(SpotlightIndex.songPrefix.count))
            guard let track = library.track(atRelativePath: path),
                  let album = library.albums.first(where: { $0.tracks.contains(track) }),
                  let index = album.tracks.firstIndex(of: track) else { return nil }
            return .song(album, index: index)
        }
        if identifier.hasPrefix(SpotlightIndex.albumPrefix),
           let album = library.album(id: String(identifier.dropFirst(SpotlightIndex.albumPrefix.count))) {
            return .album(album)
        }
        return nil
    }
}

// MARK: - Siri and Shortcuts

struct PlayFavouritesIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Favourites"
    static let description = IntentDescription("Plays the songs you hearted.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = QuickPlay.playFavourites(player: AppModel.player, library: AppModel.library)
        return .result(dialog: IntentDialog(stringLiteral: outcome.text))
    }
}

struct ShuffleAllIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Shuffle All Songs"
    static let description = IntentDescription("Plays every song in the library in random order.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = QuickPlay.shuffleAll(player: AppModel.player, library: AppModel.library)
        return .result(dialog: IntentDialog(stringLiteral: outcome.text))
    }
}

struct PlayPauseIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play or Pause"
    static let description = IntentDescription("Pauses the song playing, or plays it again.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = QuickPlay.playPause(player: AppModel.player)
        return .result(dialog: IntentDialog(stringLiteral: outcome.text))
    }
}

struct NextSongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Next Song"
    static let description = IntentDescription("Skips to the next song in the queue.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = QuickPlay.next(player: AppModel.player)
        return .result(dialog: IntentDialog(stringLiteral: outcome.text))
    }
}

struct PlaylistEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Playlist"
    static let defaultQuery = PlaylistQuery()

    let id: UUID
    let name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    init(_ playlist: Playlist) {
        id = playlist.id
        name = playlist.name
    }
}

struct PlaylistQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [PlaylistEntity] {
        identifiers.compactMap { AppModel.playlists.playlist($0).map(PlaylistEntity.init) }
    }

    @MainActor
    func entities(matching string: String) async throws -> [PlaylistEntity] {
        let wanted = string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return AppModel.playlists.byName.filter {
            $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current).contains(wanted)
        }.map(PlaylistEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [PlaylistEntity] {
        AppModel.playlists.byName.map(PlaylistEntity.init)
    }
}

struct PlayPlaylistIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Playlist"
    static let description = IntentDescription("Plays one of your playlists from the start.")

    @Parameter(title: "Playlist")
    var playlist: PlaylistEntity

    static var parameterSummary: some ParameterSummary { Summary("Play \(\.$playlist)") }

    init() {}

    init(playlist: PlaylistEntity) { self.playlist = playlist }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = QuickPlay.play(AppModel.playlists.playlist(playlist.id), player: AppModel.player, library: AppModel.library)
        return .result(dialog: IntentDialog(stringLiteral: outcome.text))
    }
}

struct HiResShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayFavouritesIntent(), phrases: [
            "Play my favourites in \(.applicationName)",
            "Play favourites in \(.applicationName)",
            "Play my favorites in \(.applicationName)",
        ], shortTitle: "Play Favourites", systemImageName: "heart.fill")
        AppShortcut(intent: ShuffleAllIntent(), phrases: [
            "Shuffle all songs in \(.applicationName)",
            "Shuffle my music in \(.applicationName)",
        ], shortTitle: "Shuffle All", systemImageName: "shuffle")
        AppShortcut(intent: PlayPlaylistIntent(), phrases: [
            "Play \(\.$playlist) in \(.applicationName)",
            "Play playlist \(\.$playlist) in \(.applicationName)",
        ], shortTitle: "Play Playlist", systemImageName: "music.note.list")
        AppShortcut(intent: PlayPauseIntent(), phrases: [
            "Pause \(.applicationName)",
            "Resume \(.applicationName)",
        ], shortTitle: "Play or Pause", systemImageName: "playpause.fill")
        AppShortcut(intent: NextSongIntent(), phrases: [
            "Next song in \(.applicationName)",
            "Skip this song in \(.applicationName)",
        ], shortTitle: "Next Song", systemImageName: "forward.fill")
    }
}

@main
struct HiResPlayerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var settings: AppSettings
    @State private var library: LibraryStore
    @State private var player: PlayerController
    @State private var importer = ImportController()
    @State private var playlists: PlaylistStore
    @State private var openedBackup: OpenedBackup?

    init() {
        let s = AppModel.settings
        let p = AppModel.player
        _settings = State(initialValue: s)
        _library = State(initialValue: AppModel.library)
        _playlists = State(initialValue: AppModel.playlists)
        _player = State(initialValue: p)
        HiResShortcuts.updateAppShortcutParameters()
        #if targetEnvironment(macCatalyst)
        Task { @MainActor in
            MacReceiverKeepAlive.activate()
            CompanionSyncService.shared.start(player: p)
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .sheet(item: $openedBackup) { BackupView(opened: $0.url) }
                .modifier(AppliesSettingsChanges())
                .environment(settings)
                .environment(library)
                .environment(player)
                .environment(importer)
                .environment(playlists)
                .onOpenURL { url in
                    if LibraryBackup.isBackup(url) {
                        openedBackup = OpenedBackup(url: url)
                    } else {
                        importer.run([url], library: library)
                    }
                }
                .onAppear {
                    CompanionSyncService.shared.start(player: player)
                    BackgroundStandbyAudio.shared.setEnabled(settings.keepIPadReadyInBackground)
                    BackgroundStandbyAudio.shared.setLockScreenControlsWhileSending(settings.lockScreenControlsWhileSending)
                    let args = ProcessInfo.processInfo.arguments
                    if args.contains("--clear-test-tones") {
                        let tonesDir = LibraryStore.musicRoot.appendingPathComponent("Test Tones", isDirectory: true)
                        try? FileManager.default.removeItem(at: tonesDir)
                    }
                    if args.contains("--simulate-error") {
                        player.errorMessage = "Sample rate 768 kHz was refused by this output device. Tap Retry Track or Rescan Library."
                    }
                    if args.contains("--seed-test-tones") {
                        Task.detached(priority: .userInitiated) { [library] in
                            _ = try? TestTones.generate()
                            await MainActor.run { library.rescan() }
                        }
                    } else {
                        library.rescan()
                    }
                }
                .onChange(of: settings.keepIPadReadyInBackground) { _, enabled in
                    BackgroundStandbyAudio.shared.setEnabled(enabled)
                }
                .onChange(of: settings.lockScreenControlsWhileSending) { _, enabled in
                    BackgroundStandbyAudio.shared.setLockScreenControlsWhileSending(enabled)
                }
        }
        .commands {
            CommandMenu("Playback") {
                let companion = CompanionSyncService.shared
                let controlCompanion = companion.remoteSnapshot != nil && !player.showsOwnSong(remoteActive: true)
                let isPlayingNow = controlCompanion ? (companion.remoteSnapshot?.isPlaying ?? false) : player.isPlaying

                Button(isPlayingNow ? "Pause" : "Play") {
                    if controlCompanion {
                        companion.triggerPlayPauseFromMac()
                    } else {
                        player.togglePlayPause()
                    }
                }
                .keyboardShortcut(.space, modifiers: [])
                // Sync Lyrics uses Space to mark a line.
                .disabled(player.lyricsSyncOpen)

                Button("Next Track") {
                    if controlCompanion {
                        companion.sendRemoteCommand(.nextTrack)
                    } else {
                        player.next()
                    }
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command])

                Button("Previous Track") {
                    if controlCompanion {
                        companion.sendRemoteCommand(.previousTrack)
                    } else {
                        player.previous()
                    }
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command])

                Divider()

                Button("Lyrics") { PlayerPanelRequest.shared.pending = .lyrics }
                    .keyboardShortcut("l", modifiers: [.command])

                Button("Equalizer") { PlayerPanelRequest.shared.pending = .equalizer }
                    .keyboardShortcut("e", modifiers: [.command])

                Divider()

                Button("Rescan Library") {
                    library.rescan()
                }
                .keyboardShortcut("r", modifiers: [.command])
            }
        }
        .onChange(of: scenePhase) { _, phase in
            let needsBackgroundAudio = settings.keepIPadReadyInBackground
                || player.isDirectMacOutput
                || player.isPlayingDirectRemote
                || CompanionSyncService.shared.isReceivingDirectStream
            if phase == .active {
                library.rescan()
                CompanionSyncService.shared.handleAppBecameActive()
                if needsBackgroundAudio {
                    BackgroundStandbyAudio.shared.ensureStandbyActiveIfNeeded()
                }
            } else if phase == .background {
                if settings.keepIPadReadyInBackground {
                    BackgroundStandbyAudio.shared.setEnabled(true)
                }
                if needsBackgroundAudio {
                    BackgroundStandbyAudio.shared.ensureStandbyActiveIfNeeded()
                }
            }
        }
    }
}
