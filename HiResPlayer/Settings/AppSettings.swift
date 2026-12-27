import Foundation
import Observation

/// How DSD (DSF / DFF) files are played.
enum DSDMode: String, CaseIterable, Identifiable, Codable {
    /// Convert DSD to high-resolution PCM inside the app (works with every DAC and the iPhone itself).
    case pcm
    /// Send DSD unchanged to the DAC packed in 24-bit PCM frames (DoP). Needs a DoP-capable USB DAC.
    /// Falls back to PCM automatically if the DAC or iOS cannot run at the DoP rate.
    case dop

    var id: String { rawValue }
    var label: String {
        switch self {
        case .pcm: return "Convert to PCM"
        case .dop: return "DoP (DSD over PCM)"
        }
    }
}

/// Optional upsampling of PCM files before they reach the DAC.
enum UpsampleMode: String, CaseIterable, Identifiable, Codable {
    case auto, off, x2, x4, max
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto (recommended for file + output)"
        case .off: return "Off (bit-perfect)"
        case .x2: return "2× (e.g. 44.1 → 88.2 kHz)"
        case .x4: return "4× (e.g. 44.1 → 176.4 kHz)"
        case .max: return "Maximum (up to the max rate below)"
        }
    }

    /// Target rate for a file at `rate`. Stays in the same family (44.1k or 48k multiples), at most 384 kHz.
    func targetRate(for rate: Double, maxRate: Double = 384_000) -> Double {
        guard rate > 0 else { return rate }
        let cap = maxRate
        var factor: Double
        switch self {
        case .off, .auto: return rate
        case .x2: factor = 2
        case .x4: factor = 4
        case .max: factor = 64
        }
        var target = rate
        while factor > 1 && target * 2 <= cap {
            target *= 2
            factor /= 2
        }
        return target
    }
}

enum ReplayGainMode: String, CaseIterable, Identifiable, Codable {
    case off, track, album
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Off"
        case .track: return "Track"
        case .album: return "Album"
        }
    }
}

enum RepeatMode: String, Codable {
    case off, all, one
}

/// All user settings, persisted in UserDefaults.
@Observable
final class AppSettings {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    // MARK: Pure Sound

    /// Plays songs as they are in the file. It only overrides: the Equalizer, Adaptive Loudness, ReplayGain,
    /// upsampling and rate matching keep their own values and count again when it is switched off.
    /// Change it with `PlayerController.setPureSound`, so the song playing follows and doesn't jump in level.
    var pureSound: Bool { didSet { defaults.set(pureSound, forKey: "pureSound") } }

    // What applies now, with Pure Sound counted in. Playback reads these, never the stored values above or below.
    var activeUpsampleMode: UpsampleMode { pureSound ? .off : upsampleMode }
    var activeReplayGainMode: ReplayGainMode { pureSound ? .off : replayGainMode }
    var activeMatchSampleRate: Bool { pureSound || matchSampleRate }
    var activeAdaptiveLoudness: Bool { !pureSound && adaptiveLoudness }
    var activeEQEnabled: Bool { !pureSound && eqEnabled }

    // MARK: Output

    /// Ask iOS to switch the output (USB DAC) to the sample rate of each file.
    var matchSampleRate: Bool { didSet { defaults.set(matchSampleRate, forKey: "matchSampleRate") } }
    /// Upsample PCM files (integer multiples) with the Mastering-quality converter.
    var upsampleMode: UpsampleMode { didSet { defaults.set(upsampleMode.rawValue, forKey: "upsample") } }
    /// Highest rate upsampling may use (set to what your DAC supports). 384 000, 192 000 or 96 000 Hz.
    var upsampleMaxRate: Double { didSet { defaults.set(upsampleMaxRate, forKey: "upsampleMax") } }
    /// Show a banner when a track starts playing bit-perfect (or native DSD via DoP).
    var bitPerfectAlert: Bool { didSet { defaults.set(bitPerfectAlert, forKey: "bitPerfectAlert") } }
    /// Tell iOS this is a long-form audio (music) app. Turn off if a DAC misbehaves with it.
    var longFormAudio: Bool { didSet { defaults.set(longFormAudio, forKey: "longFormAudio") } }
    /// Exclusive USB DAC access on Mac (`kAudioDevicePropertyHogMode`). Off by default so system alerts keep working.
    var macHogMode: Bool { didSet { defaults.set(macHogMode, forKey: "macHogMode") } }

    // MARK: Wireless

    /// Lower loud tracks by up to 1 dB before a lossy Bluetooth codec (Bluetooth headphones and USB transmitters only).
    var wirelessHeadroom: Bool { didSet { defaults.set(wirelessHeadroom, forKey: "wirelessHeadroom") } }
    /// ISO 226:2023 equal-loudness contour at quiet iPhone volumes (personal headphones / speaker only; bypassed on USB DACs).
    var adaptiveLoudness: Bool { didSet { defaults.set(adaptiveLoudness, forKey: "adaptiveLoudness") } }

    // MARK: Lyrics

    /// Look up synced lyrics on LRCLIB for songs with no .lrc file and no lyrics tag. Off by default.
    var fetchLyricsOnline: Bool { didSet { defaults.set(fetchLyricsOnline, forKey: "fetchLyricsOnline") } }
    /// Also write lyrics found on LRCLIB as "Song.lrc" next to the song, when it has no .lrc yet. Off by default.
    var saveLyricsFiles: Bool { didSet { defaults.set(saveLyricsFiles, forKey: "saveLyricsFiles") } }
    /// Automatic lookups keep only synced lyrics (plain text is left for Search LRCLIB by hand). On by default.
    var syncedLyricsOnly: Bool { didSet { defaults.set(syncedLyricsOnly, forKey: "syncedLyricsOnly") } }

    // MARK: Display

    /// Let the app turn sideways with the phone. Off keeps it upright (handy when listening lying down).
    var allowLandscape: Bool {
        didSet {
            defaults.set(allowLandscape, forKey: "allowLandscape")
            Task { @MainActor in Orientation.update() }
        }
    }
    /// Now Playing background: a slowly drifting gradient of the cover's colours (on), or the blurred cover (off).
    var colorBackground: Bool { didSet { defaults.set(colorBackground, forKey: "colorBackground") } }
    /// Automatically present the full-window Mirror when an iPhone on the local network starts playing.
    var autoOpenMacMirror: Bool { didSet { defaults.set(autoOpenMacMirror, forKey: "autoOpenMacMirror") } }
    /// Fine-tuning offset (-300..+300 ms) for acoustic speaker alignment when playing Mac + iPad together.
    var multiRoomSyncOffsetMs: Int { didSet { defaults.set(multiRoomSyncOffsetMs, forKey: "multiRoomSyncOffsetMs") } }
    /// Songs and albums can be found in Spotlight (Search on the Home Screen). Off takes them out again.
    /// The Settings screen sends the library again when it changes (`SpotlightIndex.update`).
    var showInSpotlight: Bool { didSet { defaults.set(showInSpotlight, forKey: "showInSpotlight") } }
    /// Keep iPad listening in the background via silent mixable audio keep-alive (opt-in; iPad only).
    var keepIPadReadyInBackground: Bool { didSet { defaults.set(keepIPadReadyInBackground, forKey: "keepIPadReadyInBackground") } }
    /// iPhone: while it sends music to a Mac or iPad, show the player on the Lock Screen (non-mixable keep-alive;
    /// AirPods may switch to the iPhone). Off by default.
    var lockScreenControlsWhileSending: Bool {
        didSet { defaults.set(lockScreenControlsWhileSending, forKey: "lockScreenControlsWhileSending") }
    }
    /// Answers to "is this USB output a Bluetooth transmitter?", keyed by output ID. They win over name detection.
    var transmitterOverrides: [String: Bool] {
        didSet { defaults.set(transmitterOverrides, forKey: OutputKind.transmitterOverridesKey) }
    }

    // MARK: DSD

    var dsdMode: DSDMode { didSet { defaults.set(dsdMode.rawValue, forKey: "dsdMode") } }
    /// Target PCM rate for DSD conversion (88 200, 176 400 or 352 800 Hz).
    var dsdPCMRate: Double { didSet { defaults.set(dsdPCMRate, forKey: "dsdPCMRate") } }
    /// Level boost applied after DSD to PCM conversion. SACD 0 dB is 50 % modulation, so +6 dB restores CD-like level.
    /// Used when `dsdAutoGain` is off.
    var dsdGainDB: Double { didSet { defaults.set(dsdGainDB, forKey: "dsdGainDB") } }
    /// Choose the DSD level from the album's measured true peak, so loud SACD masters don't clip. On by default.
    var dsdAutoGain: Bool { didSet { defaults.set(dsdAutoGain, forKey: "dsdAutoGain") } }
    /// 6th-order 50 kHz Scarlet Book low-pass filter on high-rate DSD → PCM conversion (176.4 / 352.8 kHz).
    var dsdUltrasonicFilter: Bool { didSet { defaults.set(dsdUltrasonicFilter, forKey: "dsdUltrasonicFilter") } }

    // MARK: ReplayGain

    var replayGainMode: ReplayGainMode { didSet { defaults.set(replayGainMode.rawValue, forKey: "rgMode") } }
    var replayGainPreampDB: Double { didSet { defaults.set(replayGainPreampDB, forKey: "rgPreamp") } }
    /// Gain for files without ReplayGain tags (only used when ReplayGain is on).
    var replayGainFallbackDB: Double { didSet { defaults.set(replayGainFallbackDB, forKey: "rgFallback") } }
    var replayGainPreventClipping: Bool { didSet { defaults.set(replayGainPreventClipping, forKey: "rgNoClip") } }

    // MARK: EQ

    var eqEnabled: Bool { didSet { defaults.set(eqEnabled, forKey: "eqEnabled") } }
    var eqBands: [Float] { didSet { defaults.set(eqBands, forKey: "eqBands") } }
    var eqPresetName: String { didSet { defaults.set(eqPresetName, forKey: "eqPreset") } }
    /// The 10-band graphic EQ, or a parametric headphone profile.
    var eqMode: EQMode { didSet { defaults.set(eqMode.rawValue, forKey: "eqMode") } }
    /// Imported headphone profiles, saved in eq-profiles.json.
    var eqProfiles: [EQProfile] { didSet { EQProfileStore.save(eqProfiles) } }
    /// Profile picked by hand. It applies on outputs that have no profile of their own.
    var eqProfileID: UUID? { didSet { defaults.set(eqProfileID?.uuidString, forKey: "eqProfileID") } }
    /// How a filter's Q becomes the bandwidth Apple's EQ takes. The EQ accuracy check picks the one that fits best.
    var eqBandwidthMapping: BandwidthMapping {
        didSet { defaults.set(eqBandwidthMapping.rawValue, forKey: "eqBandwidthMapping") }
    }

    // MARK: Playback

    var shuffle: Bool { didSet { defaults.set(shuffle, forKey: "shuffle") } }
    var repeatMode: RepeatMode { didSet { defaults.set(repeatMode.rawValue, forKey: "repeat") } }

    private init() {
        let d = UserDefaults.standard
        d.register(defaults: [
            "pureSound": false,
            "matchSampleRate": true,
            "upsample": UpsampleMode.off.rawValue,
            "upsampleMax": 384_000.0,
            "bitPerfectAlert": true,
            "longFormAudio": true,
            "macHogMode": false,
            "wirelessHeadroom": true,
            "adaptiveLoudness": false,
            "fetchLyricsOnline": false,
            "saveLyricsFiles": false,
            "syncedLyricsOnly": true,
            "allowLandscape": true,
            "colorBackground": true,
            "autoOpenMacMirror": true,
            "multiRoomSyncOffsetMs": 0,
            "keepIPadReadyInBackground": false,
            "lockScreenControlsWhileSending": false,
            "showInSpotlight": true,
            "dsdMode": DSDMode.pcm.rawValue,
            "dsdPCMRate": 176_400.0,
            "dsdGainDB": 6.0,
            "dsdAutoGain": true,
            "dsdUltrasonicFilter": false,
            "rgMode": ReplayGainMode.off.rawValue,
            "rgPreamp": 0.0,
            "rgFallback": 0.0,
            "rgNoClip": true,
            "eqEnabled": false,
            "eqPreset": "Flat",
            "eqMode": EQMode.graphic.rawValue,
            "eqBandwidthMapping": BandwidthMapping.warped.rawValue,
            "shuffle": false,
            "repeat": RepeatMode.off.rawValue,
        ])
        pureSound = d.bool(forKey: "pureSound")
        matchSampleRate = d.bool(forKey: "matchSampleRate")
        upsampleMode = UpsampleMode(rawValue: d.string(forKey: "upsample") ?? "") ?? .off
        upsampleMaxRate = d.double(forKey: "upsampleMax")
        bitPerfectAlert = d.bool(forKey: "bitPerfectAlert")
        longFormAudio = d.bool(forKey: "longFormAudio")
        macHogMode = d.bool(forKey: "macHogMode")
        wirelessHeadroom = d.bool(forKey: "wirelessHeadroom")
        adaptiveLoudness = d.bool(forKey: "adaptiveLoudness")
        fetchLyricsOnline = d.bool(forKey: "fetchLyricsOnline")
        saveLyricsFiles = d.bool(forKey: "saveLyricsFiles")
        syncedLyricsOnly = d.bool(forKey: "syncedLyricsOnly")
        allowLandscape = d.bool(forKey: "allowLandscape")
        colorBackground = d.bool(forKey: "colorBackground")
        autoOpenMacMirror = d.bool(forKey: "autoOpenMacMirror")
        multiRoomSyncOffsetMs = d.integer(forKey: "multiRoomSyncOffsetMs")
        keepIPadReadyInBackground = d.bool(forKey: "keepIPadReadyInBackground")
        lockScreenControlsWhileSending = d.bool(forKey: "lockScreenControlsWhileSending")
        showInSpotlight = d.bool(forKey: "showInSpotlight")
        transmitterOverrides = (d.dictionary(forKey: OutputKind.transmitterOverridesKey) as? [String: Bool]) ?? [:]
        dsdMode = DSDMode(rawValue: d.string(forKey: "dsdMode") ?? "") ?? .pcm
        dsdPCMRate = d.double(forKey: "dsdPCMRate")
        dsdGainDB = d.double(forKey: "dsdGainDB")
        dsdAutoGain = d.bool(forKey: "dsdAutoGain")
        dsdUltrasonicFilter = d.bool(forKey: "dsdUltrasonicFilter")
        replayGainMode = ReplayGainMode(rawValue: d.string(forKey: "rgMode") ?? "") ?? .off
        replayGainPreampDB = d.double(forKey: "rgPreamp")
        replayGainFallbackDB = d.double(forKey: "rgFallback")
        replayGainPreventClipping = d.bool(forKey: "rgNoClip")
        eqEnabled = d.bool(forKey: "eqEnabled")
        let bands = (d.array(forKey: "eqBands") as? [Float]) ?? (d.array(forKey: "eqBands") as? [Double])?.map { Float($0) }
        eqBands = (bands?.count == EQPreset.frequencies.count) ? bands! : Array(repeating: 0, count: EQPreset.frequencies.count)
        eqPresetName = d.string(forKey: "eqPreset") ?? "Flat"
        eqMode = EQMode(rawValue: d.string(forKey: "eqMode") ?? "") ?? .graphic
        eqProfiles = EQProfileStore.load()
        eqProfileID = d.string(forKey: "eqProfileID").flatMap { UUID(uuidString: $0) }
        eqBandwidthMapping = BandwidthMapping(rawValue: d.string(forKey: "eqBandwidthMapping") ?? "") ?? .warped
        shuffle = d.bool(forKey: "shuffle")
        repeatMode = RepeatMode(rawValue: d.string(forKey: "repeat") ?? "") ?? .off
    }

    /// Snapshot used by the audio thread, for the output in use now.
    var processing: ProcessingSettings {
        processing(forOutputUID: AudioSessionManager.outputUID,
                   outputKind: AudioSessionManager.outputKind,
                   outputVolume: AudioSessionManager.outputVolume)
    }

    /// Snapshot used by the audio thread, with the EQ chosen for output `uid`.
    func processing(forOutputUID uid: String,
                    outputKind: OutputKind = AudioSessionManager.outputKind,
                    outputVolume: Float = AudioSessionManager.outputVolume) -> ProcessingSettings {
        let eq = activeEQ(forOutputUID: uid)
        let contour = (activeAdaptiveLoudness && outputKind.supportsAdaptiveLoudness)
            ? ISO226Loudness.contour(forOutputVolume: outputVolume)
            : .off
        return ProcessingSettings(
            eqFilters: eq.filters,
            eqPreampDB: eq.preampDB,
            eqName: eq.name,
            eqBandwidthMapping: eqBandwidthMapping,
            loudnessContour: contour,
            replayGainMode: activeReplayGainMode,
            replayGainPreampDB: replayGainPreampDB,
            replayGainFallbackDB: replayGainFallbackDB,
            replayGainPreventClipping: replayGainPreventClipping
        )
    }

    /// The EQ that applies on output `uid`: a profile set for that output, otherwise the 10-band EQ
    /// or the profile picked by hand. The Equalizer switch turns all of them off.
    /// Pure Sound pauses it.
    func activeEQ(forOutputUID uid: String) -> ActiveEQ {
        if pureSound && eqEnabled {
            return ActiveEQ(name: "Paused", filters: [], preampDB: 0, isOutputProfile: false)
        }
        guard eqEnabled else { return ActiveEQ(name: "Off", filters: [], preampDB: 0, isOutputProfile: false) }
        if let own = eqProfiles.first(where: { $0.isTied(to: uid) }) {
            return ActiveEQ(name: own.name, filters: own.filters, preampDB: own.safePreampDB, isOutputProfile: true)
        }
        switch eqMode {
        case .graphic:
            let filters = EQFilter.graphic(gains: eqBands)
            return ActiveEQ(name: eqPresetName, filters: filters, preampDB: EQMath.safePreampDB(filters), isOutputProfile: false)
        case .profile:
            guard let profile = selectedProfile else {
                return ActiveEQ(name: "None", filters: [], preampDB: 0, isOutputProfile: false)
            }
            return ActiveEQ(name: profile.name, filters: profile.filters, preampDB: profile.safePreampDB, isOutputProfile: false)
        }
    }

    /// Uses a 10-band preset. Any preset that changes the sound also turns the Equalizer on,
    /// so picking one is never silently ignored.
    func selectEQPreset(named name: String) {
        eqPresetName = name
        guard let preset = EQPreset.all.first(where: { $0.name == name }) else { return }
        eqBands = preset.gains
        if preset.gains.contains(where: { $0 != 0 }) { eqEnabled = true }
    }

    /// The profile picked by hand, if it still exists.
    var selectedProfile: EQProfile? { eqProfiles.first { $0.id == eqProfileID } }

    var dsd: DSDSettings {
        DSDSettings(mode: dsdMode, pcmRate: dsdPCMRate, gainDB: dsdGainDB, ultrasonicFilter: dsdUltrasonicFilter)
    }

    // MARK: Backup

    /// Settings a backup carries. Not here: what belongs to one device or one moment (linked folders, history).
    private static let backupKeys = [
        "pureSound", "matchSampleRate", "upsample", "upsampleMax", "bitPerfectAlert", "longFormAudio", "macHogMode",
        "wirelessHeadroom", "adaptiveLoudness", "fetchLyricsOnline", "saveLyricsFiles", "syncedLyricsOnly",
        "allowLandscape", "colorBackground", "autoOpenMacMirror", "multiRoomSyncOffsetMs", "keepIPadReadyInBackground",
        "lockScreenControlsWhileSending", "showInSpotlight",
        OutputKind.transmitterOverridesKey, "dsdMode", "dsdPCMRate", "dsdGainDB", "dsdAutoGain", "dsdUltrasonicFilter",
        "rgMode", "rgPreamp", "rgFallback", "rgNoClip", "eqEnabled", "eqBands", "eqPreset", "eqMode", "eqProfileID",
        "eqBandwidthMapping", "shuffle", "repeat",
    ]

    func backupValues() -> [String: Any] {
        var values: [String: Any] = [:]
        for key in Self.backupKeys { values[key] = defaults.object(forKey: key) }
        return values
    }

    /// Takes over the values that are there and make sense; anything else stays as it is.
    func apply(backup v: [String: Any]) {
        func on(_ key: String, _ path: ReferenceWritableKeyPath<AppSettings, Bool>) {
            if let value = v[key] as? Bool, self[keyPath: path] != value { self[keyPath: path] = value }
        }
        func number(_ key: String, _ range: ClosedRange<Double>, _ path: ReferenceWritableKeyPath<AppSettings, Double>) {
            if let value = v[key] as? Double, range.contains(value), self[keyPath: path] != value { self[keyPath: path] = value }
        }
        func oneOf(_ key: String, _ values: [Double], _ path: ReferenceWritableKeyPath<AppSettings, Double>) {
            if let value = v[key] as? Double, values.contains(value), self[keyPath: path] != value { self[keyPath: path] = value }
        }
        func choice<T: RawRepresentable & Equatable>(_ key: String, _ path: ReferenceWritableKeyPath<AppSettings, T>)
            where T.RawValue == String {
            if let raw = v[key] as? String, let value = T(rawValue: raw), self[keyPath: path] != value { self[keyPath: path] = value }
        }
        on("pureSound", \.pureSound)
        on("matchSampleRate", \.matchSampleRate)
        choice("upsample", \.upsampleMode)
        oneOf("upsampleMax", [96_000, 192_000, 384_000, 768_000], \.upsampleMaxRate)
        on("bitPerfectAlert", \.bitPerfectAlert)
        on("longFormAudio", \.longFormAudio)
        on("macHogMode", \.macHogMode)
        on("wirelessHeadroom", \.wirelessHeadroom)
        on("adaptiveLoudness", \.adaptiveLoudness)
        on("fetchLyricsOnline", \.fetchLyricsOnline)
        on("saveLyricsFiles", \.saveLyricsFiles)
        on("syncedLyricsOnly", \.syncedLyricsOnly)
        on("allowLandscape", \.allowLandscape)
        on("colorBackground", \.colorBackground)
        on("autoOpenMacMirror", \.autoOpenMacMirror)
        if let ms = v["multiRoomSyncOffsetMs"] as? Int, (-300...300).contains(ms) { multiRoomSyncOffsetMs = ms }
        on("keepIPadReadyInBackground", \.keepIPadReadyInBackground)
        on("lockScreenControlsWhileSending", \.lockScreenControlsWhileSending)
        on("showInSpotlight", \.showInSpotlight)
        if let answers = v[OutputKind.transmitterOverridesKey] as? [String: Bool] { transmitterOverrides = answers }
        choice("dsdMode", \.dsdMode)
        oneOf("dsdPCMRate", [88_200, 176_400, 352_800], \.dsdPCMRate)
        oneOf("dsdGainDB", [0, 3, 6], \.dsdGainDB)
        on("dsdAutoGain", \.dsdAutoGain)
        on("dsdUltrasonicFilter", \.dsdUltrasonicFilter)
        choice("rgMode", \.replayGainMode)
        number("rgPreamp", -15...15, \.replayGainPreampDB)
        number("rgFallback", -15...0, \.replayGainFallbackDB)
        on("rgNoClip", \.replayGainPreventClipping)
        on("eqEnabled", \.eqEnabled)
        if let bands = v["eqBands"] as? [Double], bands.count == EQPreset.frequencies.count,
           bands.allSatisfy({ abs($0) <= 24 }) { eqBands = bands.map { Float($0) } }
        if let name = v["eqPreset"] as? String { eqPresetName = name }
        choice("eqMode", \.eqMode)
        if let id = v["eqProfileID"] as? String, let uuid = UUID(uuidString: id),
           eqProfiles.contains(where: { $0.id == uuid }) { eqProfileID = uuid }
        choice("eqBandwidthMapping", \.eqBandwidthMapping)
        choice("repeat", \.repeatMode)
        on("shuffle", \.shuffle)
    }

    func resetToRecommendedDefaults() {
        pureSound = false
        matchSampleRate = true
        upsampleMode = .off
        upsampleMaxRate = 384_000.0
        bitPerfectAlert = true
        longFormAudio = true
        macHogMode = false
        wirelessHeadroom = true
        adaptiveLoudness = false
        fetchLyricsOnline = false
        saveLyricsFiles = false
        syncedLyricsOnly = true
        allowLandscape = true
        colorBackground = true
        autoOpenMacMirror = true
        multiRoomSyncOffsetMs = 0
        keepIPadReadyInBackground = false
        lockScreenControlsWhileSending = false
        showInSpotlight = true
        dsdMode = .pcm
        dsdPCMRate = 176_400.0
        dsdGainDB = 6.0
        dsdAutoGain = true
        dsdUltrasonicFilter = false
        replayGainMode = .off
        replayGainPreampDB = 0.0
        replayGainFallbackDB = 0.0
        replayGainPreventClipping = true
        eqEnabled = false
        eqBands = Array(repeating: 0, count: EQPreset.frequencies.count)
        eqPresetName = "Flat"
        eqMode = .graphic
        eqBandwidthMapping = .warped
        // The EQ profiles themselves stay; none is picked by hand any more.
        eqProfileID = nil
        transmitterOverrides = [:]
    }
}

/// Value copies of the settings, safe to hand to the audio queue.
struct ProcessingSettings: Equatable {
    /// Filters the EQ applies, already chosen for the output in use (empty when the EQ is off).
    var eqFilters: [EQFilter]
    /// EQ pre-amp in dB (0 or negative), so boosted filters never clip.
    var eqPreampDB: Float
    var eqName: String
    var eqBandwidthMapping: BandwidthMapping
    /// Volume-adaptive ISO 226:2023 equal-loudness contour (bypassed when off or on USB DAC/transmitter).
    var loudnessContour: ISO226Loudness.Contour = .off
    var replayGainMode: ReplayGainMode
    var replayGainPreampDB: Double
    var replayGainFallbackDB: Double
    var replayGainPreventClipping: Bool

    /// Anything for the EQ to do. When it's off or flat the EQ unit is bypassed and never touches the samples.
    var eqIsActive: Bool { eqPreampDB != 0 || eqFilters.contains { $0.gain != 0 } }
}

/// The EQ in use on one output.
struct ActiveEQ {
    var name: String
    var filters: [EQFilter]
    var preampDB: Float
    /// A profile set for this output (it turns on by itself when the output connects).
    var isOutputProfile: Bool
}

struct DSDSettings: Equatable {
    var mode: DSDMode
    var pcmRate: Double
    var gainDB: Double
    var ultrasonicFilter: Bool = false
}

struct EQPreset: Identifiable, Hashable {
    static let frequencies: [Float] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    let name: String
    let gains: [Float]
    var id: String { name }

    static let all: [EQPreset] = [
        EQPreset(name: "Flat", gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        EQPreset(name: "Bass Boost", gains: [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]),
        EQPreset(name: "Bass Cut", gains: [-6, -5, -3, -1, 0, 0, 0, 0, 0, 0]),
        EQPreset(name: "Treble Boost", gains: [0, 0, 0, 0, 0, 1, 2, 4, 5, 6]),
        EQPreset(name: "Treble Cut", gains: [0, 0, 0, 0, 0, -1, -2, -4, -5, -6]),
        EQPreset(name: "Vocal", gains: [-2, -2, -1, 1, 3, 3, 2, 1, 0, -1]),
        EQPreset(name: "Loudness", gains: [5, 4, 2, 0, -1, 0, 0, 1, 3, 4]),
        EQPreset(name: "Harman-ish IEM", gains: [4, 4, 3, 1, 0, 0, 1, 2, -1, -2]),
        EQPreset(name: "Classical", gains: [3, 2, 1, 0, 0, 0, -1, -1, 1, 2]),
        EQPreset(name: "Jazz", gains: [3, 2, 1, 1, -1, -1, 0, 1, 2, 3]),
        EQPreset(name: "Rock", gains: [4, 3, 2, 0, -1, -1, 1, 2, 3, 3]),
    ]
}
