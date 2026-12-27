import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerController.self) private var player

    @State private var showWiFi = false
    @State private var showHiResSync = false
    @State private var showBackup = false
    @State private var searchText = Self.launchSearchQuery
    /// Only used at launch (screenshots); rows open their pages with ordinary links.
    @State private var launchPage = Self.requestedLaunchPage

    typealias RowID = SettingsSearch.ID

    /// Pages behind a row of this screen.
    enum Page: String, Hashable {
        case advanced, loudness, lyrics, folders
    }

    /// `--settings-search <query>` pre-fills the search field (used for screenshots).
    /// Debug builds only; Release always starts with an empty search field.
    private static var launchSearchQuery: String {
        launchValue(after: "--settings-search") ?? ""
    }

    /// `--settings-page <advanced|loudness|lyrics|folders>` opens that page (debug builds only).
    private static var requestedLaunchPage: Page? {
        launchValue(after: "--settings-page").flatMap { Page(rawValue: $0) }
    }

    private static func launchValue(after flag: String) -> String? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
        #else
        return nil
        #endif
    }

    /// Rows that actually exist right now on this platform and device.
    static var availableRowIDs: Set<String> {
        var ids = SettingsSearch.allIDs
        #if targetEnvironment(macCatalyst)
        ids.subtract([RowID.adaptiveLoudness, RowID.landscape, RowID.longFormAudio, RowID.iPadStandby,
                      RowID.lockScreenWhileSending])
        #else
        ids.remove(RowID.hogMode)
        if UIDevice.current.userInterfaceIdiom != .pad { ids.remove(RowID.iPadStandby) }
        // Only the iPhone sends with the casting keep-alive (BackgroundStandbyAudio.setRemoteCastingActive).
        if UIDevice.current.userInterfaceIdiom == .pad { ids.remove(RowID.lockScreenWhileSending) }
        // iPad turns every way on its own.
        if UIDevice.current.userInterfaceIdiom == .pad { ids.remove(RowID.landscape) }
        #endif
        if !(AudioSessionManager.isUSBOutput && AudioSessionManager.outputKind != .earPodsUSBC) {
            ids.remove(RowID.transmitter)
        }
        if !CompanionSyncService.isReceiverDevice {
            ids.subtract([RowID.macMirror, RowID.iPadStandby])
        } else {
            ids.remove(RowID.lockScreenWhileSending)
        }
        if SigningExpiry.daysLeft == nil { ids.remove(RowID.signingExpiry) }
        return ids
    }

    var body: some View {
        // Read so the rows follow the output, which can have an Equalizer profile of its own.
        let _ = player.routeRevision
        let searching = SettingsSearch.isActive(searchText)
        let available = Self.availableRowIDs
        // A search shows every matching row here, also the ones that live on a page of their own.
        let visibleIDs = searching ? SettingsSearch.matchingIDs(query: searchText, among: available)
            : available.intersection(SettingsSearch.firstPageIDs)
        let show: (String) -> Bool = { visibleIDs.contains($0) }
        let showSection: (SettingsSearch.Section) -> Bool = { SettingsSearch.sectionHasMatch($0, in: visibleIDs) }

        Form {
            if showSection(.sound) {
                Section {
                    soundRows(show: show)
                } header: {
                    SettingsSectionHeader(section: .sound)
                }
            }

            if showSection(.music) {
                Section {
                    musicRows(show: show)
                } header: {
                    SettingsSectionHeader(section: .music)
                }
            }

            if showSection(.connect) {
                Section {
                    connectRows(show: show, searching: searching)
                } header: {
                    SettingsSectionHeader(section: .connect)
                }
            }

            if showSection(.lyrics) {
                Section {
                    lyricsRows(show: show)
                } header: {
                    SettingsSectionHeader(section: .lyrics)
                }
            }

            if searching && showSection(.advanced) {
                Section {
                    AdvancedOutputRows(show: show)
                    AdvancedDSDRows(show: show)
                    AdvancedLibraryRows(show: show)
                    AdvancedToolRows(show: show)
                } header: {
                    SettingsSectionHeader(section: .advanced)
                }
            }

            if showSection(.about) || !searching {
                Section {
                    aboutRows(show: show, searching: searching)
                } header: {
                    SettingsSectionHeader(section: .about)
                }
            }
        }
        .overlay {
            if searching && visibleIDs.isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .navigationTitle("Settings")
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Settings")
        .navigationDestination(item: $launchPage) { page in
            switch page {
            case .advanced: AdvancedSettingsView().hidesBarUnderPlayer()
            case .loudness: EqualLoudnessView().hidesBarUnderPlayer()
            case .lyrics: OnlineLyricsSettingsView().hidesBarUnderPlayer()
            case .folders: LinkedFoldersView().hidesBarUnderPlayer()
            }
        }
        .sheet(isPresented: $showWiFi) { WiFiTransferView() }
        .sheet(isPresented: $showBackup) { BackupView() }
        .sheet(isPresented: $showHiResSync) {
            HiResSyncSheet()
                .environment(player)
                .environment(settings)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    // MARK: Rows

    @ViewBuilder
    private func soundRows(show: (String) -> Bool) -> some View {
        @Bindable var settings = settings
        if show(RowID.pureSound) {
            PureSoundRow()
        }
        if show(RowID.equalizer) {
            NavigationLink {
                EQView().hidesBarUnderPlayer()
            } label: {
                LabeledContent("Equalizer", value: settings.activeEQ(forOutputUID: AudioSessionManager.outputUID).name)
            }
        }
        if show(RowID.replayGain) {
            NavigationLink {
                EqualLoudnessView().hidesBarUnderPlayer()
            } label: {
                LabeledContent("Equal Loudness", value: settings.pureSound && settings.replayGainMode != .off
                               ? "Paused" : settings.replayGainMode.label)
            }
        }
        if show(RowID.scanLoudness) {
            NavigationLink("Scan Loudness") { LoudnessScanView().hidesBarUnderPlayer() }
        }
        #if !targetEnvironment(macCatalyst)
        if show(RowID.adaptiveLoudness) {
            SettingsToggle(title: "Adaptive Loudness",
                           detail: "Fuller bass and treble at low volume, on personal headphones or the speaker.",
                           isOn: $settings.adaptiveLoudness)
            .disabled(settings.pureSound)
        }
        #endif
    }

    @ViewBuilder
    private func musicRows(show: (String) -> Bool) -> some View {
        if show(RowID.wifiTransfer) {
            Button("Wi-Fi Transfer…") { showWiFi = true }
        }
        if show(RowID.linkFolder) {
            NavigationLink {
                LinkedFoldersView().hidesBarUnderPlayer()
            } label: {
                let count = ExternalFolderStore.shared.folders.count
                LabeledContent("Link Music Folder", value: count == 0 ? "None" : "\(count)")
            }
        }
        if show(RowID.backup) {
            Button("Back Up & Restore…") { showBackup = true }
        }
    }

    @ViewBuilder
    private func connectRows(show: @escaping (String) -> Bool, searching: Bool) -> some View {
        if show(RowID.hiResSync) {
            Button { showHiResSync = true } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Mac, iPad and iPhone")
                            .foregroundStyle(.primary)
                        Text(CompanionSyncService.shared.connectionStatusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .accessibilityHint("Opens Hi-Res Connect")
            #if targetEnvironment(macCatalyst)
            // Stays in view here: without it the Mac just seems to find no iPhone.
            if CompanionSyncService.shared.localNetworkNotice != .none {
                VStack(alignment: .leading, spacing: 6) {
                    Text(CompanionSyncService.localNetworkBlockedText(
                        isMac: true,
                        certain: CompanionSyncService.shared.localNetworkNotice == .certain
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Settings") {
                        CompanionSyncService.shared.openLocalNetworkSettings()
                    }
                }
                .padding(.vertical, 2)
            }
            #endif
        }
        if searching {
            HiResConnectOptions(show: show)
        }
    }

    @ViewBuilder
    private func lyricsRows(show: (String) -> Bool) -> some View {
        @Bindable var settings = settings
        if show(RowID.onlineLyrics) {
            NavigationLink {
                OnlineLyricsSettingsView().hidesBarUnderPlayer()
            } label: {
                LabeledContent("Find Lyrics Online", value: settings.fetchLyricsOnline ? "On" : "Off")
            }
        }
        if show(RowID.nowPlayingBackground) {
            Picker("Player Background", selection: $settings.colorBackground) {
                Text("Colour Gradient").tag(true)
                Text("Blurred Artwork").tag(false)
            }
        }
    }

    @ViewBuilder
    private func aboutRows(show: (String) -> Bool, searching: Bool) -> some View {
        if show(RowID.signingExpiry), let days = SigningExpiry.daysLeft {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("App Works Until", value: SigningExpiry.dateText)
                    .foregroundStyle(SigningExpiry.isSoon ? .orange : .primary)
                if days <= 2 {
                    Text("Renew soon: let your Mac's renew script run over Wi-Fi, or press Cmd+R in Xcode. Music and settings stay.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        if !searching {
            NavigationLink("Advanced") { AdvancedSettingsView().hidesBarUnderPlayer() }
        }
        if show(RowID.about) {
            NavigationLink("About Apex Hi-Res Player") { AboutView().hidesBarUnderPlayer() }
        }
    }
}

/// Sends the changes that decide how a song plays to the player. On the app's root, so it works once for every
/// Settings page. (The Equalizer screens send their own; Pure Sound goes through `PlayerController.setPureSound`.)
struct AppliesSettingsChanges: ViewModifier {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerController.self) private var player

    func body(content: Content) -> some View {
        content
            .onChange(of: settings.matchSampleRate) { player.playbackSettingsChanged() }
            .onChange(of: settings.longFormAudio) { AudioSessionManager.configure() }
            .onChange(of: settings.macHogMode) { player.outputSettingsChanged() }
            .onChange(of: settings.upsampleMode) { player.playbackSettingsChanged() }
            .onChange(of: settings.upsampleMaxRate) { player.playbackSettingsChanged() }
            .onChange(of: settings.replayGainMode) { player.playbackSettingsChanged() }
            .onChange(of: settings.replayGainPreampDB) { player.playbackSettingsChanged() }
            .onChange(of: settings.replayGainFallbackDB) { player.playbackSettingsChanged() }
            .onChange(of: settings.replayGainPreventClipping) { player.playbackSettingsChanged() }
            .onChange(of: settings.wirelessHeadroom) { player.playbackSettingsChanged() }
            .onChange(of: settings.adaptiveLoudness) { player.settingsChanged() }
            .onChange(of: settings.multiRoomSyncOffsetMs) { oldVal, newVal in
                player.applyLiveSyncOffsetChange(from: oldVal, to: newVal)
            }
            .modifier(AppliesDSDChanges())
    }
}

private struct AppliesDSDChanges: ViewModifier {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerController.self) private var player

    func body(content: Content) -> some View {
        content
            .onChange(of: settings.dsdMode) { player.playbackSettingsChanged() }
            .onChange(of: settings.dsdPCMRate) { player.playbackSettingsChanged() }
            .onChange(of: settings.dsdGainDB) { player.playbackSettingsChanged() }
            .onChange(of: settings.dsdAutoGain) { player.playbackSettingsChanged() }
            .onChange(of: settings.dsdUltrasonicFilter) { player.playbackSettingsChanged() }
    }
}

/// A switch with a title and a line of explanation. At accessibility text sizes the explanation goes under the
/// title and switch at full width; VoiceOver reads title and explanation together either way.
struct SettingsToggle: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                Toggle(title, isOn: $isOn)
                    .accessibilityLabel(Text("\(title), \(detail)"))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
        } else {
            Toggle(isOn: $isOn) {
                SettingsRowText(title: title, detail: detail)
            }
        }
    }
}

/// A row title with one or two lines of plain explanation under it.
struct SettingsRowText: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The Pure Sound switch: first in Settings, and at the top of Signal Path.
struct PureSoundRow: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerController.self) private var player

    var body: some View {
        SettingsToggle(title: "Pure Sound", detail: detail,
                       isOn: Binding(get: { settings.pureSound }, set: { player.setPureSound($0) }))
    }

    private var detail: String {
        var text = settings.pureSound
            ? "On: the Equalizer, loudness changes and upsampling are paused. Your own settings come back when you turn this off."
            : "Pauses the Equalizer, loudness changes and upsampling with one tap."
        if player.isDirectMacOutput {
            text += " The Mac or iPad playing now has its own switch."
        } else if player.status.isBluetooth {
            text += " Bluetooth still compresses it."
        }
        return text
    }
}

/// Settings > Equal Loudness: ReplayGain and the loudness scan.
struct EqualLoudnessView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                Picker("Equal Loudness", selection: $settings.replayGainMode) {
                    ForEach(ReplayGainMode.allCases) { Text($0.label).tag($0) }
                }
            } footer: {
                Text("Plays every song about equally loud (ReplayGain). Track levels each song; Album keeps the differences inside an album."
                     + (settings.pureSound ? " Paused now by Pure Sound." : ""))
            }
            if settings.replayGainMode != .off {
                Section {
                    Stepper(value: $settings.replayGainPreampDB, in: -15...15, step: 0.5) {
                        LabeledContent("Pre-amp", value: String(format: "%+.1f dB", settings.replayGainPreampDB))
                    }
                    Stepper(value: $settings.replayGainFallbackDB, in: -15...0, step: 0.5) {
                        LabeledContent("Untagged Files", value: String(format: "%+.1f dB", settings.replayGainFallbackDB))
                    }
                    Toggle("Prevent Clipping", isOn: $settings.replayGainPreventClipping)
                }
            }
            Section {
                NavigationLink {
                    LoudnessScanView().hidesBarUnderPlayer()
                } label: {
                    LabeledContent("Scan Loudness", value: "\(LoudnessStore.shared.entries.count) measured")
                }
            } footer: {
                Text("Measures songs that have no loudness information yet.")
            }
        }
        .navigationTitle("Equal Loudness")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings > Find Lyrics Online.
struct OnlineLyricsSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @State private var cleared = false

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                Toggle("Find Synced Lyrics Online (LRCLIB)", isOn: $settings.fetchLyricsOnline)
                if settings.fetchLyricsOnline {
                    Toggle("Synced Lyrics Only", isOn: $settings.syncedLyricsOnly)
                    Toggle("Save Found Lyrics as .lrc Files", isOn: $settings.saveLyricsFiles)
                }
            }
            Section {
                Button("Clear Cached Online Lyrics", role: .destructive) {
                    OnlineLyrics.clearCache()
                    cleared = true
                }
                .disabled(cleared)
            } footer: {
                Text(cleared ? "Cleared. Lyrics you picked or removed by hand are kept."
                     : "Lyrics you picked or removed by hand are kept.")
            }
        }
        .navigationTitle("Lyrics Online")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings > Link Music Folder: folders played where they are.
struct LinkedFoldersView: View {
    @Environment(LibraryStore.self) private var library
    @State private var picking = false

    var body: some View {
        let store = ExternalFolderStore.shared
        Form {
            Section {
                Button { picking = true } label: {
                    Label("Link Music Folder…", systemImage: "folder.badge.plus")
                }
                ForEach(store.folders) { folder in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(folder.name).font(.subheadline.weight(.medium))
                            Text(folder.displayPath).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            store.removeFolder(id: folder.id)
                            library.rescan()
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Unlink \(folder.name)")
                    }
                }
            } footer: {
                Text("Plays FLAC, ALAC, WAV, CUE and DSD straight from the folder or an external drive, without copying the files. Unlinking never deletes music.")
            }
        }
        .navigationTitle("Linked Folders")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                for u in urls { _ = ExternalFolderStore.shared.addFolder(u) }
                library.rescan()
            }
        }
    }
}

/// Switches that belong to Hi-Res Connect, shown in its sheet and in a Settings search.
struct HiResConnectOptions: View {
    @Environment(AppSettings.self) private var settings
    var show: (String) -> Bool

    /// The options this device has.
    static var available: Set<String> {
        SettingsView.availableRowIDs.intersection([SettingsSearch.ID.macMirror, SettingsSearch.ID.iPadStandby,
                                                   SettingsSearch.ID.lockScreenWhileSending])
    }

    var body: some View {
        @Bindable var settings = settings
        if show(SettingsSearch.ID.macMirror) {
            SettingsToggle(title: "Open the Player When iPhone Plays",
                           detail: "Shows the full player here as soon as your iPhone starts a song.",
                           isOn: $settings.autoOpenMacMirror)
        }
        if show(SettingsSearch.ID.iPadStandby) {
            SettingsToggle(title: "Keep Ready in Background",
                           detail: "Keeps the iPad listening on Wi-Fi with other apps open or the screen locked. Uses extra battery; open the app once after a restart.",
                           isOn: $settings.keepIPadReadyInBackground)
        }
        if show(SettingsSearch.ID.lockScreenWhileSending) {
            SettingsToggle(title: "Lock Screen Controls While Sending",
                           detail: "Shows the player on the iPhone's Lock Screen while a Mac or iPad plays. AirPods may switch to the iPhone.",
                           isOn: $settings.lockScreenControlsWhileSending)
        }
    }
}

// MARK: - Advanced

/// Settings > Advanced.
struct AdvancedSettingsView: View {
    @Environment(PlayerController.self) private var player

    var body: some View {
        // Read so the USB transmitter row follows the output.
        let _ = player.routeRevision
        let available = SettingsView.availableRowIDs
        let show: (String) -> Bool = { available.contains($0) }
        Form {
            Section("Output") { AdvancedOutputRows(show: show) }
            Section("DSD") { AdvancedDSDRows(show: show) }
            Section("Library and Display") { AdvancedLibraryRows(show: show) }
            Section("Tools") { AdvancedToolRows(show: show) }
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AdvancedOutputRows: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerController.self) private var player
    @State private var showSignalPath = false
    var show: (String) -> Bool

    typealias RowID = SettingsSearch.ID

    var body: some View {
        @Bindable var settings = settings
        let overrides = settings.transmitterOverrides
        let outputUID = AudioSessionManager.outputUID
        if show(RowID.signalPath) {
            Button { showSignalPath = true } label: {
                LabeledContent("Signal Path…", value: AudioSessionManager.routeName)
            }
            .sheet(isPresented: $showSignalPath) {
                OutputInfoView()
                    .environment(player)
                    .environment(settings)
                    .presentationDetents([.medium, .large])
            }
        }
        if show(RowID.transmitter) {
            Toggle("Bluetooth Transmitter (USB)", isOn: Binding(
                get: { overrides[outputUID] ?? OutputKind.looksLikeTransmitter(AudioSessionManager.routeName) },
                set: { isTransmitter in
                    settings.transmitterOverrides[outputUID] = isTransmitter
                    player.outputSettingsChanged()
                }
            ))
        }
        if show(RowID.bitPerfectAlert) {
            Toggle("Notify When Bit-perfect", isOn: $settings.bitPerfectAlert)
        }
        if show(RowID.matchSampleRate) {
            SettingsToggle(title: "Match Output Sample Rate",
                           detail: "USB DACs run at each song's own rate, so nothing is converted. Off: every song is converted to the output's current rate."
                               + (settings.pureSound && !settings.matchSampleRate ? " Pure Sound uses it now." : ""),
                           isOn: $settings.matchSampleRate)
        }
        if show(RowID.wirelessHeadroom) {
            SettingsToggle(title: "Wireless Headroom (-1 dB)",
                           detail: "Lowers songs that peak above -1 dB before Bluetooth compresses them, so loud parts don't distort.",
                           isOn: $settings.wirelessHeadroom)
        }
        if show(RowID.upsampling) {
            VStack(alignment: .leading, spacing: 6) {
                Picker("PCM Upsampling", selection: $settings.upsampleMode) {
                    ForEach(UpsampleMode.allCases) { Text($0.label).tag($0) }
                }
                if settings.upsampleMode != .off {
                    Picker("Max Upsampling Rate", selection: $settings.upsampleMaxRate) {
                        Text("96 kHz").tag(96_000.0)
                        Text("192 kHz").tag(192_000.0)
                        Text("384 kHz").tag(384_000.0)
                        Text("768 kHz").tag(768_000.0)
                    }
                }
                Text("Raises 44.1 and 48 kHz songs to a higher rate before the DAC. The song is converted on purpose, so it isn't bit-perfect."
                     + (settings.pureSound && settings.upsampleMode != .off ? " Paused now by Pure Sound." : ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
        #if targetEnvironment(macCatalyst)
        if show(RowID.hogMode) {
            SettingsToggle(title: "Exclusive Mac DAC Mode (Hog Mode)",
                           detail: "Locks your USB DAC for this app, so macOS never mixes or converts the sound. Other apps and alerts are silent while playing.",
                           isOn: $settings.macHogMode)
        }
        #else
        if show(RowID.longFormAudio) {
            SettingsToggle(title: "Long-form Audio Session Policy",
                           detail: "Uses AirPlay 2 and the Lock Screen as Apple Music does. Turn off only if a USB DAC refuses to change its sample rate.",
                           isOn: $settings.longFormAudio)
        }
        #endif
    }
}

private struct AdvancedDSDRows: View {
    @Environment(AppSettings.self) private var settings
    var show: (String) -> Bool

    typealias RowID = SettingsSearch.ID

    var body: some View {
        @Bindable var settings = settings
        if show(RowID.dsdPlayback) {
            VStack(alignment: .leading, spacing: 6) {
                Picker("DSD Playback", selection: $settings.dsdMode) {
                    ForEach(DSDMode.allCases) { Text($0.label).tag($0) }
                }
                Text("DoP sends native DSD to a USB DAC that supports it (176.4 kHz or higher). Turn the DAC's volume down for the first test.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
        if show(RowID.dsdPCMRate) {
            Picker("PCM Rate for DSD", selection: $settings.dsdPCMRate) {
                Text("88.2 kHz").tag(88_200.0)
                Text("176.4 kHz").tag(176_400.0)
                Text("352.8 kHz").tag(352_800.0)
            }
        }
        if show(RowID.dsdGain) {
            VStack(alignment: .leading, spacing: 6) {
                // Nil stands for Auto.
                Picker("DSD to PCM Gain", selection: Binding<Double?>(
                    get: { settings.dsdAutoGain ? nil : settings.dsdGainDB },
                    set: { gain in
                        settings.dsdAutoGain = gain == nil
                        if let gain { settings.dsdGainDB = gain }
                    }
                )) {
                    Text("Auto").tag(Double?.none)
                    Text("0 dB").tag(Double?.some(0))
                    Text("+3 dB").tag(Double?.some(3))
                    Text("+6 dB").tag(Double?.some(6))
                }
                Text("Auto measures an album's loudest peak in the background and plays it as loud as it can without clipping (up to +6 dB). Until it is measured, it plays at 0 dB.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
        if show(RowID.ultrasonicFilter) {
            SettingsToggle(title: "50 kHz Ultrasonic Filter",
                           detail: "Takes away DSD's high noise, which you can't hear, at 176.4 and 352.8 kHz.",
                           isOn: $settings.dsdUltrasonicFilter)
        }
    }
}

private struct AdvancedLibraryRows: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    var show: (String) -> Bool

    typealias RowID = SettingsSearch.ID

    var body: some View {
        @Bindable var settings = settings
        if show(RowID.rescan) {
            Button("Rescan Library") { library.rescan() }
        }
        if show(RowID.spotlight) {
            Toggle("Show Songs in Spotlight", isOn: $settings.showInSpotlight)
                .onChange(of: settings.showInSpotlight) {
                    SpotlightIndex.shared.update(tracks: library.tracks, albums: library.albums)
                }
        }
        #if !targetEnvironment(macCatalyst)
        if show(RowID.landscape) {
            Toggle("Allow Landscape Orientation", isOn: $settings.allowLandscape)
        }
        #endif
    }
}

private struct AdvancedToolRows: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerController.self) private var player
    @Environment(LibraryStore.self) private var library
    @State private var toneMessage: String?
    @State private var resetMessage: String?
    @State private var confirmReset = false
    var show: (String) -> Bool

    typealias RowID = SettingsSearch.ID

    var body: some View {
        if show(RowID.testTones) {
            Button("Create 1 kHz DAC Test Tones") { makeTestTones() }
            if let toneMessage {
                Text(toneMessage).font(.footnote).foregroundStyle(.secondary)
            }
        }
        if show(RowID.resetDefaults) {
            Button("Reset to Recommended Defaults") { confirmReset = true }
                .confirmationDialog("Reset all settings?", isPresented: $confirmReset, titleVisibility: .visible) {
                    Button("Reset Settings", role: .destructive) { reset() }
                } message: {
                    Text("Your music, playlists, lyrics and Equalizer profiles stay.")
                }
            if let resetMessage {
                Text(resetMessage).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func reset() {
        // First, so a song that gets louder without the Equalizer rises softly.
        player.setPureSound(true)
        settings.resetToRecommendedDefaults()
        // What the output is may have changed too (transmitter answers): the song restarts where it is.
        player.settingsChanged()
        player.outputSettingsChanged()
        SpotlightIndex.shared.update(tracks: library.tracks, albums: library.albums)
        resetMessage = "Settings are back to the recommended ones."
    }

    private func makeTestTones() {
        toneMessage = "Creating…"
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Int, Error> in
                Result { try TestTones.generate() }
            }.value
            switch result {
            case .success(let n):
                toneMessage = n == 0 ? "Test tones are already in Folders > Test Tones." : "Added \(n) test tones to Folders > Test Tones."
            case .failure(let error):
                toneMessage = "Couldn't create test tones: \(error.localizedDescription)"
            }
            library.rescan()
        }
    }
}

// MARK: - Section icons

/// The coloured tile in front of a Settings section title, as in iOS Settings: a white symbol on a rounded square.
struct SettingsTile: Equatable {
    let symbol: String
    /// sRGB, 0xRRGGBB. Each one keeps the white symbol at 3:1 contrast or more.
    let rgb: UInt32

    var color: Color {
        Color(.sRGB, red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255,
              blue: Double(rgb & 0xFF) / 255)
    }

    /// Nil for About, which shows the app's own logo.
    static func forSection(_ section: SettingsSearch.Section) -> SettingsTile? {
        switch section {
        case .sound: return SettingsTile(symbol: "hifispeaker.fill", rgb: 0xFF3B30)          // red
        case .music: return SettingsTile(symbol: "music.note.list", rgb: 0xD86400)           // orange
        case .connect: return SettingsTile(symbol: "wifi", rgb: 0x248A3D)                    // green
        case .lyrics: return SettingsTile(symbol: "quote.bubble.fill", rgb: 0x007AFF)        // blue
        case .advanced: return SettingsTile(symbol: "waveform.path.ecg", rgb: 0x0A8A99)      // teal
        case .about: return nil
        }
    }

    /// WCAG contrast ratio of white against this tile.
    var contrastWithWhite: Double {
        func linear(_ c: UInt32) -> Double {
            let v = Double(c & 0xFF) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let l = 0.2126 * linear(rgb >> 16) + 0.7152 * linear(rgb >> 8) + 0.0722 * linear(rgb)
        return 1.05 / (l + 0.05)
    }
}

/// The tile alone. Decoration: VoiceOver reads only the title beside it.
struct SettingsIcon: View {
    let section: SettingsSearch.Section
    @ScaledMetric(relativeTo: .body) private var scaledSize: CGFloat = 26
    /// Grows with the text size but stops at 44 pt, so at the largest sizes the title keeps its width
    /// (long titles were split inside words next to a 73 pt tile).
    private var size: CGFloat { min(scaledSize, 44) }

    var body: some View {
        Group {
            if let tile = SettingsTile.forSection(section) {
                Image(systemName: tile.symbol)
                    .font(.system(size: size * 0.55, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(tile.color, in: .rect(cornerRadius: size * 0.225, style: .continuous))
            } else {
                Image("AppLogo")
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(.rect(cornerRadius: size * 0.225, style: .continuous))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Tile and title as a section heading: readable, not in capitals.
struct SettingsSectionHeader: View {
    let section: SettingsSearch.Section

    var body: some View {
        HStack(spacing: 10) {
            SettingsIcon(section: section)
            Text(section.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .textCase(nil)
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - About

enum AboutInfo {
    static let decoders = "FLAC, ALAC, WAV, AIFF, MP3, AAC, APE, WavPack, Opus, Vorbis, DSF, DFF"
    static let engine = "SFBAudioEngine + AVAudioEngine + CoreAudio"

    /// "Version 3.0 (28)", read from the app's Info.plist.
    static func versionText(bundle: Bundle = .main) -> String {
        let info = bundle.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "Version \(version) (\(build))"
    }
}

/// Keeps a list at a readable width on iPad and Mac; no change on iPhone.
private struct ReadableWidth: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
            .background(Color(.systemGroupedBackground))
    }
}

/// Settings > About Apex Hi-Res Player.
struct AboutView: View {
    @Environment(LibraryStore.self) private var library
    @ScaledMetric(relativeTo: .title) private var logoSize: CGFloat = 120

    var body: some View {
        let size = min(logoSize, 200)
        Form {
            Section {
                VStack(spacing: 10) {
                    Image("AppLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: size, height: size)
                        .clipShape(.rect(cornerRadius: size * 0.225, style: .continuous))
                        .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
                        .padding(.bottom, 6)
                        .accessibilityLabel("Apex Hi-Res Player app icon")
                    Text("Apex Hi-Res Player")
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)
                    Text(AboutInfo.versionText())
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .listRowBackground(Color.clear)
            }

            Section {
                if SigningExpiry.daysLeft != nil {
                    LabeledContent("App Works Until", value: SigningExpiry.dateText)
                        .foregroundStyle(SigningExpiry.isSoon ? .orange : .primary)
                }
                LabeledContent("Songs", value: "\(library.tracks.count)")
                LabeledContent("Albums", value: "\(library.albums.count)")
                LabeledContent("Storage Used", value: storageUsed)
            }

            Section("Sound") {
                AboutDetailRow(title: "Decoders", value: AboutInfo.decoders)
                AboutDetailRow(title: "Engine", value: AboutInfo.engine)
            }

            Section("Thanks To") {
                NavigationLink {
                    LicencesView().hidesBarUnderPlayer()
                } label: {
                    Text("Open-Source Licences")
                }
            }
        }
        .modifier(ReadableWidth())
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var storageUsed: String {
        let bytes = library.tracks.filter { !$0.isExternalLinked }.reduce(Int64(0)) { $0 + $1.fileSize }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Title above a value that may be long: the value wraps instead of being cut.
private struct AboutDetailRow: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Open-source licences

/// Third-party software inside the app. Versions are the ones pinned in Package.resolved; the texts are the
/// packages' own licence files, copied unchanged into Assets.xcassets/Licences.
struct OpenSourceLicence: Identifiable {
    let name: String
    let detail: String
    let licence: String
    let note: String
    /// Data sets in Assets.xcassets/Licences, one per licence text.
    let assets: [String]

    var id: String { name }

    var texts: [String] {
        assets.compactMap { NSDataAsset(name: $0).flatMap { String(data: $0.data, encoding: .utf8) } }
    }

    static let all: [OpenSourceLicence] = [
        OpenSourceLicence(name: "SFBAudioEngine", detail: "0.15.0", licence: "MIT; DSD-to-PCM part BSD-2-Clause-Views",
                          note: "Audio engine and decoders. Its DSD-to-PCM converter is adapted from dsd2pcm by Sebastian Gesemann.",
                          assets: ["licence-sfbaudioengine", "licence-dsd2pcm"]),
        OpenSourceLicence(name: "AVFAudioExtensions", detail: "0.5.2", licence: "MIT", note: "Used by SFBAudioEngine.",
                          assets: ["licence-avfaudioextensions"]),
        OpenSourceLicence(name: "CXXAudioRingBuffer", detail: "0.2.0", licence: "MIT", note: "Used by SFBAudioEngine.",
                          assets: ["licence-cxxaudioringbuffer"]),
        OpenSourceLicence(name: "CXXMessageQueue", detail: "0.2.3", licence: "MIT", note: "Used by SFBAudioEngine.",
                          assets: ["licence-cxxmessagequeue"]),
        OpenSourceLicence(name: "CXXQueue", detail: "0.1.1", licence: "MIT", note: "Used by SFBAudioEngine.",
                          assets: ["licence-cxxqueue"]),
        OpenSourceLicence(name: "FFmpeg", detail: "9.1 (libavcodec, libavutil)", licence: "LGPL-2.1-or-later",
                          note: "Plays the DTS stream in DTS CD files. It is a separate framework inside the app and can be replaced. Source: https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz",
                          assets: ["licence-ffmpeg"]),
        OpenSourceLicence(name: "libFLAC", detail: "flac-binary-xcframework 0.2.0", licence: "BSD-3-Clause", note: "FLAC.",
                          assets: ["licence-flac"]),
        OpenSourceLicence(name: "libogg", detail: "ogg-binary-xcframework 0.1.3", licence: "BSD-3-Clause", note: "Ogg container.",
                          assets: ["licence-ogg"]),
        OpenSourceLicence(name: "libvorbis", detail: "vorbis-binary-xcframework 0.1.2", licence: "BSD-3-Clause", note: "Ogg Vorbis.",
                          assets: ["licence-vorbis"]),
        OpenSourceLicence(name: "Opus", detail: "opus-binary-xcframework 0.3.0", licence: "BSD-3-Clause", note: "Opus.",
                          assets: ["licence-opus"]),
        OpenSourceLicence(name: "Speex", detail: "CSpeex 1.2.1", licence: "BSD-3-Clause", note: "Speex.",
                          assets: ["licence-speex"]),
        OpenSourceLicence(name: "WavPack", detail: "wavpack-binary-xcframework 0.2.0", licence: "BSD-3-Clause", note: "WavPack.",
                          assets: ["licence-wavpack"]),
        OpenSourceLicence(name: "Monkey's Audio", detail: "CXXMonkeysAudio 12.13.0", licence: "BSD-3-Clause", note: "APE.",
                          assets: ["licence-monkeysaudio"]),
        OpenSourceLicence(name: "Musepack", detail: "mpc-binary-xcframework 0.1.2", licence: "BSD-3-Clause and LGPL-2.1",
                          note: "Musepack (MPC).", assets: ["licence-musepack-bsd", "licence-musepack-lgpl"]),
        OpenSourceLicence(name: "mpg123", detail: "mpg123-binary-xcframework 0.3.1", licence: "LGPL-2.1", note: "MP3.",
                          assets: ["licence-mpg123"]),
        OpenSourceLicence(name: "LAME", detail: "lame-binary-xcframework 0.1.2", licence: "LGPL-2 (Library GPL)",
                          note: "MP3 encoder, linked by SFBAudioEngine.", assets: ["licence-lame"]),
        OpenSourceLicence(name: "libsndfile", detail: "sndfile-binary-xcframework 0.1.2", licence: "LGPL-2.1",
                          note: "Other sound file formats.", assets: ["licence-sndfile"]),
        OpenSourceLicence(name: "TTA", detail: "tta-cpp-binary-xcframework 0.1.2", licence: "LGPL-3.0",
                          note: "True Audio (TTA).", assets: ["licence-tta"]),
        OpenSourceLicence(name: "TagLib", detail: "CXXTagLib 2.3.2", licence: "MPL-1.1; utfcpp BSL-1.0",
                          note: "Reads song tags. Includes utfcpp.", assets: ["licence-taglib", "licence-utfcpp"]),
        OpenSourceLicence(name: "DUMB", detail: "CDUMB 2.0.3", licence: "DUMB licence",
                          note: "Tracker module formats. http://dumb.sf.net/", assets: ["licence-dumb"]),
    ]
}

/// Settings > About > Open-Source Licences.
struct LicencesView: View {
    var body: some View {
        List(OpenSourceLicence.all) { item in
            NavigationLink {
                LicenceTextView(item: item).hidesBarUnderPlayer()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                    Text("\(item.detail) · \(item.licence)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .modifier(ReadableWidth())
        .navigationTitle("Open-Source Licences")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct LicenceTextView: View {
    let item: OpenSourceLicence

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("\(item.detail) · \(item.licence)")
                    .font(.subheadline.weight(.semibold))
                Text(item.note)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                ForEach(Array(item.texts.enumerated()), id: \.offset) { _, text in
                    Divider()
                    Text(text)
                        .font(.caption.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .textSelection(.enabled)
            .padding()
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Backup

/// A backup file opened from Files, AirDrop or Finder.
struct OpenedBackup: Identifiable {
    let id = UUID()
    let url: URL
}

/// Hands a finished backup file to the system's Save window.
struct BackupDocument: FileDocument {
    static let readableContentTypes = [LibraryBackup.contentType]
    let url: URL?

    init(url: URL) { self.url = url }
    init(configuration: ReadConfiguration) throws { url = nil }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard let url else { throw CocoaError(.fileNoSuchFile) }
        return try FileWrapper(url: url)
    }
}

/// Settings > Back Up & Restore: one file with everything made in the app, and putting it back.
struct BackupView: View {
    /// Set when the app was opened with a backup file.
    var opened: URL?

    @Environment(AppSettings.self) private var settings
    @Environment(PlayerController.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(PlaylistStore.self) private var playlists
    @Environment(\.dismiss) private var dismiss

    @State private var busy: String?
    @State private var made: URL?
    @State private var saving = false
    @State private var choosing = false
    @State private var backup: LibraryBackup?
    @State private var found = (here: 0, missing: 0)
    @State private var withSettings = false
    @State private var message: String?
    @State private var undoDate: Date?
    @State private var confirmUndo = false

    private var stores: BackupStores { .app(playlists: playlists) }

    var body: some View {
        NavigationStack {
            Form {
                if let message {
                    Section { Text(message).accessibilityAddTraits(.updatesFrequently) }
                }
                restoreSection
                if backup == nil { createSection }
                if let undoDate {
                    Section {
                        Button("Undo Last Restore…", role: .destructive) { confirmUndo = true }
                            .confirmationDialog("Go back to how it was before the restore?", isPresented: $confirmUndo,
                                                titleVisibility: .visible) {
                                Button("Undo Restore", role: .destructive, action: undo)
                            } message: {
                                Text("Playlists, favourites, covers and lyrics changed since then go back too.")
                            }
                    } footer: {
                        Text("Restored \(undoDate.formatted(date: .abbreviated, time: .shortened)).")
                    }
                }
            }
            .disabled(busy != nil)
            .overlay {
                if let busy {
                    ProgressView(busy).padding(24).background(.regularMaterial, in: .rect(cornerRadius: 16))
                }
            }
            .navigationTitle("Back Up & Restore")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { SheetCloseButton(title: "Close") { dismiss() } }
            }
        }
        .presentationSizing(.page)
        .onAppear {
            undoDate = RestoreUndo.date(stores)
            if let opened, backup == nil, message == nil { read(opened) }
        }
    }

    // MARK: Create

    private var createSection: some View {
        Section {
            if let made {
                Button("Save to Files…", systemImage: "folder") { saving = true }
                    .fileExporter(isPresented: $saving, document: BackupDocument(url: made),
                                  contentType: LibraryBackup.contentType,
                                  defaultFilename: made.deletingPathExtension().lastPathComponent) { result in
                        switch result {
                        case .success(let url): message = "Saved \(url.lastPathComponent)."
                        case .failure(let error): message = "Couldn't save the backup: \(error.localizedDescription)"
                        }
                    }
                ShareLink(item: made) { Label("Share or AirDrop…", systemImage: "square.and.arrow.up") }
            } else {
                Button("Create Backup File", systemImage: "externaldrive.badge.plus", action: create)
            }
        } header: {
            Text("Back Up")
        } footer: {
            Text("One file with your playlists, favourites, play counts, covers, pasted and picked lyrics, EQ profiles and settings. Music files are not in it. Keep it outside the app, for example in iCloud Drive or on your Mac.")
        }
    }

    private func create() {
        message = nil
        busy = "Creating Backup…"
        let source = LibraryBackup.Source(stores: stores, tracks: library.tracks, eqProfiles: settings.eqProfiles,
                                          settings: settings.backupValues())
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { Result { try LibraryBackup(from: source).write() } }.value
            busy = nil
            switch result {
            case .success(let url): made = url
            case .failure(let error): message = "Couldn't create the backup: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Restore

    @ViewBuilder private var restoreSection: some View {
        if let backup {
            Section {
                LabeledContent("From", value: "\(backup.device), \(backup.created.formatted(date: .abbreviated, time: .shortened))")
                LabeledContent("Playlists", value: "\(backup.playlists.count)")
                LabeledContent("Favourites", value: "\(backup.favourites.count)")
                LabeledContent("Covers", value: "\(backup.covers.count)")
                LabeledContent("Lyrics", value: "\(backup.lyricsCount)")
                LabeledContent("Songs Found Here", value: "\(found.here) of \(found.here + found.missing)")
                    .foregroundStyle(found.missing > 0 ? .orange : .primary)
                Toggle("Also Restore Settings and EQ", isOn: $withSettings)
                Button("Restore", systemImage: "arrow.counterclockwise", action: restore)
                Button("Cancel") { self.backup = nil }
            } header: {
                Text("Backup File")
            } footer: {
                Text(found.missing > 0
                     ? "Some songs aren't on this device yet. Best copy the music here first. You can also restore now, and once more later: nothing is added twice."
                     : "This adds to what is here and deletes nothing. Where both have a cover or lyrics for a song, the newer one stays. You can undo it.")
            }
        } else {
            Section {
                Button("Choose Backup File…", systemImage: "doc.badge.arrow.up") { choosing = true }
                    .fileImporter(isPresented: $choosing, allowedContentTypes: [LibraryBackup.contentType, .data]) { result in
                        if case .success(let url) = result { read(url) }
                    }
            } header: {
                Text("Restore")
            } footer: {
                Text("A backup from your iPhone also works on your iPad or Mac: songs are found by file name and size, or by title, artist and album.")
            }
        }
    }

    private func read(_ url: URL) {
        message = nil
        busy = "Reading Backup…"
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { Result { try LibraryBackup.read(url) } }.value
            busy = nil
            switch result {
            case .success(let backup):
                let paths = backup.pathMap(library: library)
                found = (paths.map.count, paths.missing)
                // Another kind of device usually has another DAC and other headphones.
                withSettings = backup.device == LibraryBackup.thisDevice
                self.backup = backup
            case .failure(let error):
                message = error.localizedDescription
            }
        }
    }

    private func restore() {
        guard let backup else { return }
        busy = "Restoring…"
        Task { @MainActor in
            // One frame for the progress to show.
            try? await Task.sleep(for: .milliseconds(50))
            defer { busy = nil }
            do {
                let report = try backup.restore(into: stores, library: library, settings: settings, includeSettings: withSettings)
                self.backup = nil
                message = Self.text(report)
                refresh()
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func undo() {
        let done = RestoreUndo.undo(stores: stores, library: library, settings: settings)
        message = done ? "Everything is back as it was before the restore." : "Couldn't undo the restore. Nothing was changed."
        refresh()
    }

    private func refresh() {
        undoDate = RestoreUndo.date(stores)
        AudioSessionManager.configure()
        player.playbackSettingsChanged()
        player.refreshArtwork(from: library)
    }

    static func text(_ report: LibraryBackup.Report) -> String {
        func count(_ n: Int, _ one: String, _ many: String) -> String? { n == 0 ? nil : "\(n) \(n == 1 ? one : many)" }
        let parts = [count(report.playlists, "playlist", "playlists"), count(report.favourites, "favourite", "favourites"),
                     count(report.covers, "cover", "covers"), count(report.lyrics, "lyrics", "lyrics"),
                     count(report.plays, "play count", "play counts"),
                     count(report.listening, "day of listening time", "days of listening time"),
                     count(report.eqProfiles, "EQ profile", "EQ profiles")].compactMap { $0 }
        var text = parts.isEmpty ? "Nothing new: everything in the backup was here already."
            : "Restored " + parts.formatted(.list(type: .and)) + "."
        if report.missingSongs > 0 {
            text += " \(report.missingSongs) \(report.missingSongs == 1 ? "song isn't" : "songs aren't") on this device yet. After you copy the music, restore the same file again."
        }
        return text
    }
}
