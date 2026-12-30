import AVFoundation
import MediaPlayer
import Observation
import SFBAudioEngine
import UIKit

struct QueueEntry: Identifiable, Hashable {
    let id: UUID
    let track: Track
    init(track: Track) {
        id = UUID()
        self.track = track
    }

    /// The same entry with an updated copy of its song (a new cover), so the queue keeps its place.
    init(id: UUID, track: Track) {
        self.id = id
        self.track = track
    }
}

/// The queue as it was when the app last ran, so it opens again with the same songs at the same place, paused.
struct SavedQueue: Codable, Equatable {
    /// New for every change to the list, so a place saved for another list is never used.
    var id: UUID
    /// Library paths in play order (the same paths playlists use).
    var paths: [String]
    /// The order without Shuffle, as positions in `paths`. Nil when Shuffle is off.
    var unshuffledOrder: [Int]?
    var place: Place

    struct Place: Codable, Equatable {
        var queueID: UUID
        var index: Int
        var seconds: Double
    }
}

/// Two small files in Application Support: queue.json (the list, written only when it changes) and
/// queue-place.json (which song and where, a few bytes, written at most every 15 s while playing).
final class QueueStore: @unchecked Sendable {
    static let shared = QueueStore(directory: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])

    private let listURL: URL
    private let placeURL: URL
    private let io = DispatchQueue(label: "queue.save", qos: .utility)

    init(directory: URL) {
        listURL = directory.appendingPathComponent("queue.json")
        placeURL = directory.appendingPathComponent("queue-place.json")
    }

    func load() -> SavedQueue? {
        io.sync {
            guard let data = try? Data(contentsOf: listURL),
                  var saved = try? JSONDecoder().decode(SavedQueue.self, from: data) else { return nil }
            if let data = try? Data(contentsOf: placeURL),
               let place = try? JSONDecoder().decode(SavedQueue.Place.self, from: data), place.queueID == saved.id {
                saved.place = place
            }
            guard saved.paths.indices.contains(saved.place.index), saved.place.seconds.isFinite else { return nil }
            return saved
        }
    }

    func save(_ queue: SavedQueue) {
        io.async { [self] in
            guard let data = try? JSONEncoder().encode(queue) else { return }
            SafeAtomicWriter.write(data, to: listURL, label: "play queue")
        }
    }

    func save(_ place: SavedQueue.Place) {
        io.async { [self] in
            guard let data = try? JSONEncoder().encode(place) else { return }
            SafeAtomicWriter.write(data, to: placeURL, label: "play position")
        }
    }

    /// Waits until everything handed over is on disk (the app is about to be suspended or closed).
    func flush() { io.sync {} }
}

/// The play queue, transport controls, lock screen / Control Center integration.
@Observable
final class PlayerController {
    private(set) var queue: [QueueEntry] = [] {
        didSet {
            // A new cover keeps the entries' ids: that isn't a change of the list.
            if queue.count != oldValue.count || !zip(queue, oldValue).allSatisfy({ $0.id == $1.id }) {
                queueListChanged = true
                scheduleQueueSave()
            }
        }
    }
    private(set) var currentIndex: Int? {
        didSet { if currentIndex != oldValue { scheduleQueueSave() } }
    }
    private(set) var isPlaying = false {
        didSet {
            if isPlaying && !oldValue { mainStartsPlaying?() }
            // Any stop (Pause, a call, headphones unplugged, an error) remembers the place.
            if !isPlaying && oldValue {
                scheduleQueueSave()
                listening.saveNow()
            }
        }
    }
    /// The queue was put back after a relaunch and nothing has played since. A Mac or iPad then still shows and
    /// controls the iPhone that is playing, as it does with an empty queue.
    private(set) var isRestoredQueue = false
    /// Called at once when this player starts (any way: lock screen, headphones, another device, after a call),
    /// so the Sync window's slow player goes quiet even while the app is in the background.
    @ObservationIgnored var mainStartsPlaying: (() -> Void)?
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var status = OutputStatus()
    var errorMessage: String?
    var lastErrorIsOutputRouteIssue = false
    /// Banner text shown for a few seconds when a track starts playing bit-perfect.
    private(set) var bitPerfectBanner: String?
    /// Goes up whenever the audio output changes (plugged in, unplugged, picked in Control Center),
    /// so screens that show the output redraw even when nothing is playing.
    private(set) var routeRevision = 0
    /// What the banner says: bit-perfect, a warning (DoP with iPhone volume below max),
    /// or bit-perfect only as far as a Bluetooth transmitter.
    private(set) var bannerKind: BannerKind = .bitPerfect

    enum BannerKind {
        case bitPerfect, warning, transmitter
    }

    /// Sleep timer pauses playback (nil: off, or set to the end of the song).
    private(set) var sleepTimerEnd: Date?
    /// The sleep timer pauses when the song playing ends.
    private(set) var sleepAtTrackEnd = false
    var sleepTimerActive: Bool { sleepTimerEnd != nil || sleepAtTrackEnd }

    /// Hi-Res Connect state (iPhone direct lossless streaming to Mac / Mac remote playback).
    private(set) var isDirectMacOutput = false
    private(set) var directMacRouteSummary = ""
    private(set) var directMacIsBitPerfect = false
    private(set) var isPlayingDirectRemote = false
    @ObservationIgnored private(set) var directRemoteStreamID: UUID?
    /// Mac: keeps idle sleep away only while it plays as a receiver (lid close still sleeps).
    @ObservationIgnored private var receiverSleepActivity: NSObjectProtocol?
    /// Tests: the Hi-Res Connect service this player talks to (the app always uses `shared`).
    @ObservationIgnored var companionOverride: CompanionSyncService?
    @MainActor var companion: CompanionSyncService { companionOverride ?? .shared }

    /// A-B repeat: start and end of the part that repeats (B is nil while waiting for the second tap).
    private(set) var loopA: Double?
    private(set) var loopB: Double?

    enum ABState {
        case off, aSet, looping
    }

    var abState: ABState { loopB != nil ? .looping : (loopA != nil ? .aSet : .off) }

    var current: QueueEntry? {
        guard let currentIndex, queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }
    var upNext: [QueueEntry] {
        guard let currentIndex, currentIndex + 1 < queue.count else { return [] }
        return Array(queue[(currentIndex + 1)...])
    }

    let settings: AppSettings
    private let engine: PlaybackEngine
    @ObservationIgnored private var unshuffled: [QueueEntry] = []
    @ObservationIgnored private var currentToken: UUID?
    @ObservationIgnored private var cachedUpcoming: (key: String, track: UpcomingTrack)?
    /// The DSD gain in use for the album playing now. Kept while the album plays, so its level never jumps when the
    /// background measurement finishes; a new start picks the measured level up.
    @ObservationIgnored private var heldDSDGain: (album: String, gainDB: Double)?
    /// DSD gain chosen by the iPhone for the song it streams here (nil: an older app, or not DSD).
    @ObservationIgnored private var directRemoteDSDGainDB: Double?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var consecutiveFailures = 0
    @ObservationIgnored private var restartWork: DispatchWorkItem?
    /// How the song playing was started (rates, DoP, level), to tell whether a changed setting is for it.
    @ObservationIgnored private var currentChoice: PlaybackChoice?
    @ObservationIgnored private var pendingDirectSync: (streamID: UUID, position: Double, acousticTargetEpoch: Double)?
    @ObservationIgnored private var lastAppliedSyncOffsetMs: Int
    @ObservationIgnored private var pendingSyncOffsetDeltaMs = 0
    @ObservationIgnored private var syncOffsetDebounceWork: DispatchWorkItem?
    @ObservationIgnored private var nowPlayingArtworkKey: String?
    @ObservationIgnored private var lastRemoteNowPlayingUpdateTime: CFAbsoluteTime = 0
    @ObservationIgnored private var lastRemoteNowPlayingTrackID: UUID?
    @ObservationIgnored private var lastDirectStateSendTime: CFAbsoluteTime = 0
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var bannerToken: UUID?
    /// The output and bit-perfect state last seen, so the banner shows when it changes, not for every song.
    @ObservationIgnored private var lastBannerState: BannerState?
    @ObservationIgnored private var bannerWork: DispatchWorkItem?
    @ObservationIgnored private var sleepTimer: Timer?
    @ObservationIgnored private var sleepFading = false
    /// Runs while the level rises softly after Pure Sound was switched.
    @ObservationIgnored private var levelRiseTimer: Timer?
    /// A rise was stopped where it was (quieter, never louder) and the level goes back to full only once the
    /// engine has the change that made it end (a pause, the restart of the song, the Equalizer's pre-amp back).
    @ObservationIgnored private var levelRiseHeld = false
    /// The held level goes back to full right after the restart that is on its way.
    @ObservationIgnored private var levelRiseEndsAfterRestart = false
    @ObservationIgnored private var loopEntryID: UUID?
    @ObservationIgnored private var loopTimer: Timer?
    @ObservationIgnored private var lastLoopJump = Date.distantPast
    @ObservationIgnored private var listenToken: UUID?
    @ObservationIgnored private var listenSeconds: Double = 0
    @ObservationIgnored private var listenLast: Double = 0
    @ObservationIgnored private var listenCounted = false
    /// Where listening time goes (tests give their own).
    @ObservationIgnored var listening: ListeningTime = .shared
    @ObservationIgnored private var listeningMeter = ListeningMeter()
    /// Where the queue is remembered between launches (nil in tests that don't need it: nothing is saved).
    @ObservationIgnored private var queueStore: QueueStore?
    @ObservationIgnored private var queueSaveWork: DispatchWorkItem?
    @ObservationIgnored private var queueListChanged = false
    /// Songs were missing when the queue was put back, so the saved list no longer matches this one.
    @ObservationIgnored private var restoredWithGaps = false
    @ObservationIgnored private var savedQueueID = UUID()
    @ObservationIgnored private var lastPlaceSave: CFAbsoluteTime = 0
    static let placeSaveSeconds: Double = 15

    /// The sleep timer fades out over its last seconds.
    private static let sleepFadeSeconds: Double = 10

    init(settings: AppSettings) {
        self.settings = settings
        self.lastAppliedSyncOffsetMs = settings.multiRoomSyncOffsetMs
        engine = PlaybackEngine(processing: settings.processing)
        AudioSessionManager.configure()
        engine.onDrained = { [weak self] reason in self?.handleDrain(reason) }
        engine.onError = { [weak self] error in self?.handleError(error) }
        engine.onConfigurationChange = { [weak self] in self?.scheduleRestart(keepPlaying: nil) }
        setupRemoteCommands()
        observeSession()
        LoudnessScanner.shared.onTrackMeasured = { [weak self] path in self?.handleOnDemandMeasured(path) }
    }

    // MARK: - Remembering the queue

    /// This device's own song is the one to show and control, not the iPhone's (`remoteActive`: one is connected
    /// and has a song).
    func showsOwnSong(remoteActive: Bool) -> Bool {
        current != nil && !isPlayingDirectRemote && !(isRestoredQueue && remoteActive)
    }

    /// Turns on saving, and puts back the queue of the last launch: same songs, same place, paused.
    /// Songs that are gone are left out; when the song itself is gone, the next one is ready at its start.
    @discardableResult
    func rememberQueue(in store: QueueStore, library: LibraryStore) -> Bool {
        queueStore = store
        let nc = NotificationCenter.default
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.saveQueueNow()
                self?.queueStore?.flush()
                self?.listening.saveNow()
                self?.listening.flush()
            }
        }
        guard queue.isEmpty, !isPlayingDirectRemote, let saved = store.load() else { return false }
        let entries = saved.paths.map { path in library.findTrack(matching: path).map { QueueEntry(track: $0) } }
        let place = saved.place
        guard let start = entries.indices.first(where: { $0 >= place.index && entries[$0] != nil })
                ?? entries.indices.last(where: { entries[$0] != nil }), let song = entries[start] else { return false }
        let kept = entries.compactMap { $0 }
        queue = kept
        currentIndex = kept.firstIndex { $0.id == song.id }
        let order = saved.unshuffledOrder ?? []
        let valid = Set(order).count == entries.count && order.allSatisfy(entries.indices.contains)
        unshuffled = valid ? order.compactMap { entries[$0] } : kept
        duration = song.track.duration
        // At the very end there would be nothing left to hear.
        let resumes = start == place.index && (duration <= 0 || place.seconds < duration - 1)
        position = resumes ? max(0, place.seconds) : 0
        isRestoredQueue = true
        savedQueueID = saved.id
        restoredWithGaps = kept.count != entries.count
        queueListChanged = false
        queueSaveWork?.cancel()
        queueSaveWork = nil
        return true
    }

    /// Soon, once: a burst of changes (a whole album added, a skip through songs) is one write.
    private func scheduleQueueSave() {
        guard queueStore != nil, queueSaveWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.saveQueueNow() }
        queueSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// Saves the place, and the list if it changed. A song streamed from the iPhone is never saved, and neither is
    /// an empty queue: this device's own last queue stays.
    func saveQueueNow() {
        queueSaveWork?.cancel()
        queueSaveWork = nil
        guard let queueStore, !isPlayingDirectRemote, let currentIndex, queue.indices.contains(currentIndex),
              !isRestoredQueue || queueListChanged else { return }
        if queueListChanged || restoredWithGaps {
            guard queue.allSatisfy({ CoverStore.canHaveCover($0.track) }) else { return }
            savedQueueID = UUID()
        }
        lastPlaceSave = CFAbsoluteTimeGetCurrent()
        let place = SavedQueue.Place(queueID: savedQueueID, index: currentIndex, seconds: max(0, position))
        if queueListChanged || restoredWithGaps {
            var order: [Int]?
            if settings.shuffle {
                let index = Dictionary(queue.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
                order = unshuffled.compactMap { index[$0.id] }
            }
            queueStore.save(SavedQueue(id: savedQueueID, paths: queue.map(\.track.relativePath),
                                       unshuffledOrder: order, place: place))
            queueListChanged = false
            restoredWithGaps = false
        }
        queueStore.save(place)
    }

    // MARK: - Starting playback

    func play(_ tracks: [Track], startAt index: Int = 0) {
        guard !tracks.isEmpty else { return }
        heldDSDGain = nil
        pendingDirectSync = nil
        syncOffsetDebounceWork?.cancel()
        syncOffsetDebounceWork = nil
        pendingSyncOffsetDeltaMs = 0
        if isPlayingDirectRemote {
            isPlayingDirectRemote = false
            directRemoteStreamID = nil
            syncRemoteReceivingSession(false)
            Task { @MainActor in
                self.companion.notifyMacSwitchedToLocal()
            }
        }
        let entries = tracks.map { QueueEntry(track: $0) }
        let start = max(0, min(index, entries.count - 1))
        unshuffled = entries
        if settings.shuffle {
            var rest = entries
            let first = rest.remove(at: start)
            queue = [first] + rest.shuffled()
            currentIndex = 0
        } else {
            queue = entries
            currentIndex = start
        }
        consecutiveFailures = 0
        startCurrent(at: 0, paused: false)
        // Another song starts at its own full level (after its start, in the engine's order).
        endLevelRise()
    }

    func playDirectRemoteTrack(
        _ track: Track,
        streamID: UUID,
        startAt seconds: Double,
        paused: Bool,
        keepEngineRunning: Bool = false,
        dsdGainDB: Double? = nil,
        onReady: (@Sendable () -> Void)? = nil
    ) {
        heldDSDGain = nil
        directRemoteDSDGainDB = dsdGainDB
        pendingDirectSync = nil
        syncOffsetDebounceWork?.cancel()
        syncOffsetDebounceWork = nil
        pendingSyncOffsetDeltaMs = 0
        lastDirectStateSendTime = 0
        isPlayingDirectRemote = true
        directRemoteStreamID = streamID
        syncRemoteReceivingSession(true)
        let entry = QueueEntry(track: track)
        unshuffled = [entry]
        queue = [entry]
        currentIndex = 0
        consecutiveFailures = 0
        startCurrent(at: seconds, paused: paused, keepEngineRunning: keepEngineRunning, onReady: onReady)
        endLevelRise()
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.companion.sendMacPlaybackState(from: self)
        }
    }

    func stopDirectRemotePlayback() {
        pendingDirectSync = nil
        syncOffsetDebounceWork?.cancel()
        syncOffsetDebounceWork = nil
        pendingSyncOffsetDeltaMs = 0
        guard isPlayingDirectRemote else { return }
        lastDirectStateSendTime = 0
        isPlayingDirectRemote = false
        directRemoteStreamID = nil
        syncRemoteReceivingSession(false)
        engine.stop()
        endLevelRise()
        currentToken = nil
        isPlaying = false
        syncBackgroundStandby(activePlaybackRunning: false)
        position = 0
        queue = []
        unshuffled = []
        currentIndex = nil
        updateNowPlayingLocalOnly()
        updateReceiverSleepGuard()
    }

    /// Back after a drop with the same song still playing: keep playing, under the new stream's name.
    func adoptDirectRemoteStream(streamID: UUID) {
        guard isPlayingDirectRemote else { return }
        pendingDirectSync = nil
        directRemoteStreamID = streamID
        lastDirectStateSendTime = 0
    }

    /// Starts or seeks paused remote playback and schedules exact hardware-clock (`AVAudioTime`) playback for Mac + iPad sync.
    /// `keepIfWithin`: already playing this song (a rejoin), so leave it alone if it will be that close to the target.
    func startDirectSynced(at seconds: Double, localEpoch: Double, keepIfWithin tolerance: Double? = nil) {
        syncOffsetDebounceWork?.cancel()
        syncOffsetDebounceWork = nil
        pendingSyncOffsetDeltaMs = 0
        lastAppliedSyncOffsetMs = settings.multiRoomSyncOffsetMs
        guard current != nil else { return }
        let acousticTargetEpoch = PlaybackEngine.scheduledRenderEpoch(
            baseLocalEpoch: localEpoch,
            userOffsetMs: settings.multiRoomSyncOffsetMs,
            hardwareLatencySec: 0
        )
        if let tolerance, isPlaying, currentToken != nil, engine.hasActiveGraph {
            let projected = exactPosition + (acousticTargetEpoch - Date().timeIntervalSince1970)
            if !CompanionSyncService.needsResync(projectedPosition: projected, targetPosition: seconds, tolerance: tolerance) {
                return
            }
        }
        if currentToken == nil || !engine.hasActiveGraph {
            guard let sid = directRemoteStreamID else { return }
            pendingDirectSync = (streamID: sid, position: seconds, acousticTargetEpoch: acousticTargetEpoch)
            startCurrent(at: seconds, paused: true, keepEngineRunning: true) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, let pending = self.pendingDirectSync,
                          pending.streamID == self.directRemoteStreamID else { return }
                    self.pendingDirectSync = nil
                    self.scheduleDirectPlay(at: pending.position, acousticTargetEpoch: pending.acousticTargetEpoch)
                }
            }
            return
        }
        scheduleDirectPlay(at: seconds, acousticTargetEpoch: acousticTargetEpoch)
    }

    private func scheduleDirectPlay(at seconds: Double, acousticTargetEpoch: Double) {
        guard current != nil else { return }
        syncBackgroundStandby(activePlaybackRunning: true)
        if !isPlaying {
            AudioSessionManager.activate(preferredRate: 0)
        }
        engine.playScheduled(atPosition: seconds, localEpoch: acousticTargetEpoch) { [weak self] actualPos in
            Task { @MainActor [weak self] in
                guard let self, self.isPlayingDirectRemote else { return }
                self.errorMessage = nil
                self.lastErrorIsOutputRouteIssue = false
                self.consecutiveFailures = 0
                self.position = actualPos
                self.isPlaying = true
                self.lastDirectStateSendTime = 0
                self.startTimer()
                self.updateNowPlayingLocalOnly()
                self.companion.sendMacPlaybackState(from: self)
            }
        }
    }

    func applyLiveSyncOffsetChange(from oldMs: Int, to newMs: Int) {
        let targetMs = settings.multiRoomSyncOffsetMs
        let deltaFromApplied = targetMs - lastAppliedSyncOffsetMs
        guard deltaFromApplied != 0 else { return }
        lastAppliedSyncOffsetMs = targetMs
        guard isPlayingDirectRemote && isPlaying else { return }
        pendingSyncOffsetDeltaMs += deltaFromApplied
        syncOffsetDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let deltaMs = self.pendingSyncOffsetDeltaMs
            self.pendingSyncOffsetDeltaMs = 0
            guard deltaMs != 0, self.isPlayingDirectRemote, self.isPlaying else { return }
            self.engine.nudgePlayback(bySongSeconds: -Double(deltaMs) / 1000.0)
        }
        syncOffsetDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    func shufflePlay(_ tracks: [Track]) {
        settings.shuffle = true
        play(tracks, startAt: Int.random(in: 0..<max(1, tracks.count)))
    }

    private func startCurrent(
        at seconds: Double,
        paused: Bool,
        keepEngineRunning: Bool = false,
        onReady: (@Sendable () -> Void)? = nil
    ) {
        guard let entry = current else { return }
        isRestoredQueue = false
        if isDirectMacOutput {
            engine.pause()
            endLevelRise()
            syncBackgroundStandby(activePlaybackRunning: false)
            syncRemoteCastingKeepAlive(true)
            currentToken = nil
            cachedUpcoming = nil
            currentChoice = nil
            position = seconds
            duration = entry.track.duration
            isPlaying = !paused
            directMacRouteSummary = "Streaming Hi-Res Direct…"
            directMacIsBitPerfect = false
            lastRemoteNowPlayingUpdateTime = 0
            let track = entry.track
            Task { @MainActor [weak self] in
                guard let self else { return }
                // While the only receiver reconnects, the next song waits for it (the phone stays silent).
                guard self.companion.isConnectedToPeer
                        || self.companion.isAwaitingDroppedReceiver else {
                    self.handleDirectPeerDisconnected()
                    return
                }
                self.companion.startDirectStream(track: track, startPosition: seconds, paused: paused, targetPeerIDs: nil)
                self.updateNowPlaying()
            }
            startTimer()
            updateNowPlaying()
            holdDSDGain(track.isDSD ? dsdGainDB(for: track) : nil, for: track)
            measureDSDPeaksIfNeeded()
            return
        }
        if !paused {
            errorMessage = nil
            lastErrorIsOutputRouteIssue = false
        }
        let up = makeUpcoming(entry, after: nil)
        holdDSDGain(up.dsdGainDB, for: entry.track)
        currentChoice = playbackChoice(for: entry.track)
        currentToken = up.token
        cachedUpcoming = nil
        position = seconds
        duration = entry.track.duration
        isPlaying = !paused
        syncBackgroundStandby(activePlaybackRunning: !paused || keepEngineRunning)
        // The output may have changed (headphones connected, DAC plugged in): its own EQ profile applies.
        engine.updateProcessing(currentProcessing())
        engine.start(up, at: seconds, upcoming: upcomingAfterCurrent(token: up.token),
                     paused: paused, matchSampleRate: settings.activeMatchSampleRate,
                     keepEngineRunning: keepEngineRunning, onReady: onReady)
        startTimer()
        updateNowPlaying()
        scheduleOnDemandLoudnessIfNeeded()
    }

    // MARK: - Transport

    /// The playback time right now, read from the engine. `position` is only refreshed four times a second,
    /// which is too coarse for tapping lyrics in time.
    var exactPosition: Double {
        if isDirectMacOutput { return position }
        guard !isSeeking, let snap = engine.snapshot(), snap.token == currentToken else { return position }
        return snap.seconds
    }

    /// What is being heard now: `exactPosition` (what has been rendered) minus the output's latency, so lyrics
    /// timed with AirPods are right on speakers too. The scrubber keeps using `position`.
    var audiblePosition: Double {
        if isDirectMacOutput { return position }
        return PlayerController.audible(rendered: exactPosition, latency: outputLatency)
    }

    /// `position` (four times a second) as heard: for highlighting the line being sung.
    var audibleCoarsePosition: Double {
        if isDirectMacOutput { return position }
        return PlayerController.audible(rendered: position, latency: outputLatency)
    }

    /// The output latency, read with the position four times a second (cheap for the lyrics to use).
    @ObservationIgnored private(set) var outputLatency: Double = 0

    /// Rendered time minus the output latency (taken as 0 to 1 s), never below 0.
    static func audible(rendered: Double, latency: Double) -> Double {
        let lag = latency.isFinite ? min(max(latency, 0), 1) : 0
        return max(0, rendered - lag)
    }

    /// The Sync Lyrics window is open: Space and the arrow keys belong to it, not to the Playback menu.
    var lyricsSyncOpen = false

    func togglePlayPause() {
        isPlaying ? pause() : resume()
    }

    func pause() {
        pendingDirectSync = nil
        syncOffsetDebounceWork?.cancel()
        syncOffsetDebounceWork = nil
        pendingSyncOffsetDeltaMs = 0
        lastDirectStateSendTime = 0
        guard current != nil else { return }
        if isDirectMacOutput {
            isPlaying = false
            lastRemoteNowPlayingUpdateTime = 0
            Task { @MainActor in self.companion.sendDirectControl(.pause) }
            updateNowPlaying()
            return
        }
        engine.pause()
        // Pause first, then the level (as the sleep timer does): nothing is heard at the new level.
        endLevelRise()
        isPlaying = false
        syncBackgroundStandby(activePlaybackRunning: false)
        updateNowPlaying()
        updateReceiverSleepGuard()
        if isPlayingDirectRemote {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.companion.sendMacPlaybackState(from: self)
            }
        }
    }

    func resume() {
        guard current != nil else { return }
        lastDirectStateSendTime = 0
        if isDirectMacOutput {
            isPlaying = true
            lastRemoteNowPlayingUpdateTime = 0
            syncRemoteCastingKeepAlive(true)
            Task { @MainActor in self.companion.sendDirectControl(.resume) }
            startTimer()
            updateNowPlaying()
            return
        }
        if currentToken == nil || !engine.hasActiveGraph {
            startCurrent(at: position, paused: false)
            return
        }
        errorMessage = nil
        lastErrorIsOutputRouteIssue = false
        syncBackgroundStandby(activePlaybackRunning: true)
        AudioSessionManager.activate(preferredRate: 0)
        engine.resume()
        isPlaying = true
        startTimer()
        updateNowPlaying()
        scheduleOnDemandLoudnessIfNeeded()
        if isPlayingDirectRemote {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.companion.sendMacPlaybackState(from: self)
            }
        }
    }

    func next() {
        guard let currentIndex else { return }
        if currentIndex + 1 < queue.count {
            self.currentIndex = currentIndex + 1
        } else if settings.repeatMode == .all, !queue.isEmpty {
            self.currentIndex = 0
        } else {
            return
        }
        startCurrent(at: 0, paused: !isPlaying)
        endLevelRise()
    }

    func previous() {
        guard let currentIndex else { return }
        if position > 3 || currentIndex == 0 {
            seek(to: 0)
            return
        }
        self.currentIndex = currentIndex - 1
        startCurrent(at: 0, paused: !isPlaying)
        endLevelRise()
    }

    func seek(to seconds: Double) {
        guard current != nil else { return }
        lastDirectStateSendTime = 0
        position = seconds
        scheduleQueueSave()
        if isDirectMacOutput {
            lastRemoteNowPlayingUpdateTime = 0
            Task { @MainActor in self.companion.sendDirectControl(.seek(seconds)) }
            updateNowPlaying()
            return
        }
        if currentToken == nil || !engine.hasActiveGraph {
            startCurrent(at: seconds, paused: !isPlaying)
        } else {
            engine.seek(to: seconds, resumePlaying: isPlaying)
        }
        updateNowPlaying()
        if isPlayingDirectRemote {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.companion.sendMacPlaybackState(from: self)
            }
        }
    }

    /// While the user drags the scrubber, do not let the timer move it.
    func setScrubbing(_ on: Bool) { isSeeking = on }

    func play(entryAt index: Int) {
        guard queue.indices.contains(index) else { return }
        currentIndex = index
        startCurrent(at: 0, paused: false)
        endLevelRise()
    }

    // MARK: - Queue editing

    func playNext(_ tracks: [Track]) {
        let entries = tracks.map { QueueEntry(track: $0) }
        guard let currentIndex else {
            play(tracks)
            return
        }
        queue.insert(contentsOf: entries, at: currentIndex + 1)
        unshuffled.append(contentsOf: entries)
        refreshUpcoming()
    }

    func addToQueue(_ tracks: [Track]) {
        let entries = tracks.map { QueueEntry(track: $0) }
        guard currentIndex != nil else {
            play(tracks)
            return
        }
        queue.append(contentsOf: entries)
        unshuffled.append(contentsOf: entries)
        refreshUpcoming()
    }

    func removeFromUpNext(at offsets: IndexSet) {
        guard let currentIndex else { return }
        let absolute = offsets.map { $0 + currentIndex + 1 }.filter { queue.indices.contains($0) }
        let ids = Set(absolute.map { queue[$0].id })
        queue.removeAll { ids.contains($0.id) }
        unshuffled.removeAll { ids.contains($0.id) }
        refreshUpcoming()
    }

    func moveUpNext(from source: IndexSet, to destination: Int) {
        guard let currentIndex else { return }
        var upcoming = Array(queue[(currentIndex + 1)...])
        upcoming.move(fromOffsets: source, toOffset: destination)
        queue = Array(queue[...currentIndex]) + upcoming
        refreshUpcoming()
    }

    func clearUpNext() {
        guard let currentIndex else { return }
        queue = Array(queue[...currentIndex])
        refreshUpcoming()
    }

    func toggleShuffle() {
        settings.shuffle.toggle()
        guard let cur = current else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.companion.broadcastCurrentState(from: self)
            }
            return
        }
        if settings.shuffle {
            unshuffled = queue
            let rest = queue.filter { $0.id != cur.id }.shuffled()
            queue = [cur] + rest
            currentIndex = 0
        } else if !unshuffled.isEmpty {
            queue = unshuffled
            currentIndex = queue.firstIndex(where: { $0.id == cur.id }) ?? 0
        }
        // The order without Shuffle is part of the saved list.
        queueListChanged = true
        scheduleQueueSave()
        refreshUpcoming()
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.companion.broadcastCurrentState(from: self)
        }
    }

    func cycleRepeat() {
        switch settings.repeatMode {
        case .off: settings.repeatMode = .all
        case .all: settings.repeatMode = .one
        case .one: settings.repeatMode = .off
        }
        refreshUpcoming()
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.companion.broadcastCurrentState(from: self)
        }
    }

    // MARK: - Hi-Res Connect Direct & Multi-Room Output (iPhone <-> Mac / iPad)

    func setDirectMacOutput(_ enabled: Bool, targetPeerID: String? = nil) {
        if enabled {
            // Allow switching smoothly from one receiver to another when targetPeerID is given.
            guard !isDirectMacOutput || targetPeerID != nil else { return }
            let resumePos = isDirectMacOutput ? position : exactPosition
            let paused = !isPlaying
            if !isDirectMacOutput {
                isDirectMacOutput = true
                engine.pause()
                syncBackgroundStandby(activePlaybackRunning: false)
                currentToken = nil
                cachedUpcoming = nil
                position = resumePos
            }
            syncRemoteCastingKeepAlive(true)
            lastRemoteNowPlayingUpdateTime = 0
            directMacRouteSummary = "Connecting Hi-Res Direct…"
            directMacIsBitPerfect = false
            guard let entry = current else {
                updateNowPlaying()
                return
            }
            let track = entry.track
            let explicitTargets: Set<String>? = targetPeerID.map { [$0] }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.companion.isConnectedToPeer else {
                    self.isDirectMacOutput = false
                    self.directMacRouteSummary = ""
                    self.syncRemoteCastingKeepAlive(false)
                    return
                }
                self.companion.startDirectStream(track: track, startPosition: resumePos, paused: paused, targetPeerIDs: explicitTargets)
                self.updateNowPlaying()
            }
        } else {
            guard isDirectMacOutput else { return }
            isDirectMacOutput = false
            directMacRouteSummary = ""
            directMacIsBitPerfect = false
            lastRemoteNowPlayingUpdateTime = 0
            let resumePos = position
            let wasPlaying = isPlaying
            Task { @MainActor in
                self.companion.stopDirectStreamOnMac(onlyPeerID: nil)
            }
            if current != nil {
                if wasPlaying {
                    startCurrent(at: resumePos, paused: false)
                    syncRemoteCastingKeepAlive(false)
                } else {
                    syncRemoteCastingKeepAlive(false)
                    startCurrent(at: resumePos, paused: true)
                }
            } else {
                syncRemoteCastingKeepAlive(false)
                updateNowPlaying()
            }
        }
    }

    func setDirectTargets(_ peerIDs: Set<String>) {
        guard !peerIDs.isEmpty else {
            setDirectMacOutput(false, targetPeerID: nil)
            return
        }
        guard let entry = current else { return }
        let track = entry.track
        let resumePos = isDirectMacOutput ? position : exactPosition
        let wasPlaying = isPlaying
        if !isDirectMacOutput {
            isDirectMacOutput = true
            engine.pause()
            syncBackgroundStandby(activePlaybackRunning: false)
            syncRemoteCastingKeepAlive(true)
            lastRemoteNowPlayingUpdateTime = 0
            currentToken = nil
            cachedUpcoming = nil
            position = resumePos
            directMacRouteSummary = "Connecting Hi-Res Sync…"
            directMacIsBitPerfect = false
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.companion.isConnectedToPeer else {
                    self.isDirectMacOutput = false
                    self.directMacRouteSummary = ""
                    self.syncRemoteCastingKeepAlive(false)
                    return
                }
                self.companion.startDirectStream(track: track, startPosition: resumePos, paused: !wasPlaying, targetPeerIDs: peerIDs)
                self.updateNowPlaying()
            }
            return
        }
        syncRemoteCastingKeepAlive(true)
        lastRemoteNowPlayingUpdateTime = 0
        Task { @MainActor [weak self] in
            guard let self else { return }
            let currentIDs = self.companion.activeDirectPeerIDs
            if !currentIDs.isEmpty && currentIDs.isSubset(of: peerIDs) {
                let added = peerIDs.subtracting(currentIDs)
                if added.isEmpty { return }
                for pid in added.sorted() {
                    self.companion.joinPeerToActiveDirectStream(peerID: pid, track: track, livePosition: self.position, isPlaying: self.isPlaying)
                }
                self.updateNowPlaying()
            } else {
                self.companion.startDirectStream(track: track, startPosition: self.position, paused: !self.isPlaying, targetPeerIDs: peerIDs)
                self.updateNowPlaying()
            }
        }
    }

    func joinPeerToDirectOutput(_ peerID: String) {
        guard let entry = current else { return }
        if !isDirectMacOutput {
            setDirectTargets([peerID])
            return
        }
        let track = entry.track
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard !self.companion.activeDirectPeerIDs.contains(peerID) else { return }
            self.companion.joinPeerToActiveDirectStream(peerID: peerID, track: track, livePosition: self.position, isPlaying: self.isPlaying)
            self.updateNowPlaying()
        }
    }

    func leavePeerFromDirectOutput(_ peerID: String, switchedToLocal: Bool = false) {
        guard isDirectMacOutput else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let nowEmpty = self.companion.stopDirectStreamOnMac(onlyPeerID: peerID)
            if nowEmpty {
                if switchedToLocal {
                    self.clearDirectMacOutputPaused()
                } else {
                    self.setDirectMacOutput(false, targetPeerID: nil)
                }
            } else {
                self.updateNowPlaying()
            }
        }
    }

    func applyRemoteMacPlaybackState(_ state: CompanionMacPlaybackState) {
        guard isDirectMacOutput else { return }
        let wasPlaying = isPlaying
        let prevPosition = position
        let prevDuration = duration
        isPlaying = state.isPlaying
        if !isSeeking {
            position = state.position
        }
        if state.duration > 0 {
            duration = state.duration
        }
        directMacRouteSummary = state.routeSummary
        directMacIsBitPerfect = state.isBitPerfect || state.isDoP

        let now = CFAbsoluteTimeGetCurrent()
        let trackID = current?.id
        let isPlayingChanged = (wasPlaying != state.isPlaying)
        let positionJumped = !isSeeking && abs(state.position - prevPosition) > 1.5
        let durationChanged = state.duration > 0 && abs(prevDuration - state.duration) > 0.5
        let trackChanged = (trackID != lastRemoteNowPlayingTrackID)
        if isPlayingChanged || positionJumped || durationChanged || trackChanged || (now - lastRemoteNowPlayingUpdateTime) >= 1.0 {
            lastRemoteNowPlayingUpdateTime = now
            lastRemoteNowPlayingTrackID = trackID
            updateNowPlayingLocalOnly()
        }
    }

    func handleRemoteDirectTrackFinished(streamID: UUID) {
        guard isDirectMacOutput else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.companion.consumesFinishedStreamID(streamID) else { return }
            if self.settings.repeatMode == .one {
                self.startCurrent(at: 0, paused: false)
            } else if let idx = self.currentIndex, idx + 1 < self.queue.count {
                self.currentIndex = idx + 1
                self.startCurrent(at: 0, paused: false)
            } else if self.settings.repeatMode == .all, !self.queue.isEmpty {
                self.currentIndex = 0
                self.startCurrent(at: 0, paused: false)
            } else {
                self.isPlaying = false
                self.position = 0
                self.lastRemoteNowPlayingUpdateTime = 0
                self.syncRemoteCastingKeepAlive(false)
                self.companion.stopDirectStreamOnMac(onlyPeerID: nil)
                self.updateNowPlaying()
            }
        }
    }

    func handleDirectPeerDisconnected() {
        guard isDirectMacOutput else { return }
        isDirectMacOutput = false
        isPlaying = false
        directMacRouteSummary = ""
        directMacIsBitPerfect = false
        lastRemoteNowPlayingUpdateTime = 0
        syncRemoteCastingKeepAlive(false)
        updateNowPlayingLocalOnly()
    }

    func clearDirectMacOutputPaused() {
        guard isDirectMacOutput else { return }
        isDirectMacOutput = false
        isPlaying = false
        directMacRouteSummary = ""
        directMacIsBitPerfect = false
        lastRemoteNowPlayingUpdateTime = 0
        syncRemoteCastingKeepAlive(false)
        updateNowPlaying()
    }

    /// Call after EQ / ReplayGain / output settings change.
    func settingsChanged() {
        engine.updateProcessing(currentProcessing())
        engine.setMatchSampleRate(settings.activeMatchSampleRate)
        refreshUpcoming()
        scheduleOnDemandLoudnessIfNeeded()
    }

    /// Call after a setting that decides how a song plays changes (sample rate matching, upsampling, ReplayGain,
    /// DSD, wireless headroom). EQ and loudness change live as before; the song playing restarts where it is,
    /// paused or playing as it was, but only when the change is for that song and this device plays it itself.
    func playbackSettingsChanged() {
        settingsChanged()
        guard let entry = current else { return }
        let playsHere = !isDirectMacOutput && !isPlayingDirectRemote
        if Self.settingsChangeNeedsRestart(started: currentChoice, now: playbackChoice(for: entry.track),
                                           playsOnThisDevice: playsHere) {
            scheduleRestart(keepPlaying: nil)
        }
    }

    /// Switches Pure Sound. Without the Equalizer's pre-amp or a lowering ReplayGain the song can get louder, so it
    /// starts at the level it had and rises to the new one. The system volume is never touched.
    func setPureSound(_ on: Bool) {
        guard settings.pureSound != on else { return }
        // A rise still going (switched twice within 2 s): it stops where it is. Going to full level now would be
        // heard as a short loud moment before the Equalizer's pre-amp is back, so that waits for the engine.
        let wasRising = holdLevelRise()
        let before = appLevelDB()
        let choiceBefore = current.map { playbackChoice(for: $0.track) }
        settings.pureSound = on
        let rise = appLevelDB() - before
        let restarts = current.map { Self.settingsChangeNeedsRestart(started: choiceBefore, now: playbackChoice(for: $0.track),
                                                                     playsOnThisDevice: true) } ?? false
        // Lower the level before the change is sent: the engine handles both in this order.
        if rise > 0.5, isPlaying, !isDirectMacOutput, !status.isDoP, !sleepFading {
            startLevelRise(fromDB: -rise, after: restarts ? 0.8 : 0.1)
        }
        let restartBefore = restartWork
        playbackSettingsChanged()
        guard wasRising, levelRiseTimer == nil else { return }
        if let queued = restartWork, queued !== restartBefore, !queued.isCancelled {
            // The song restarts with the new settings: full level right after that.
            levelRiseEndsAfterRestart = true
        } else {
            // The engine gets the new settings first (its queue keeps the order), then the full level.
            endLevelRise()
        }
    }

    /// What the app itself takes off or adds to the current song's level now, in dB (Equalizer pre-amp, Adaptive
    /// Loudness pre-amp and ReplayGain).
    private func appLevelDB() -> Double {
        let p = currentProcessing()
        let gain = current.map { replayGain(for: $0.track) } ?? 1
        return Double(p.eqPreampDB) + Double(p.loudnessContour.preampDB) + 20 * log10(Double(max(gain, 0.001)))
    }

    /// Level factor `t` seconds into a rise from `fromDB` (0 or negative) that waits `wait` and then takes `length`.
    static func levelRise(fromDB: Double, at t: Double, wait: Double, length: Double = 1.5) -> Float {
        let progress = min(1, max(0, (t - wait) / length))
        return Float(pow(10, min(0, fromDB) * (1 - progress) / 20))
    }

    private func startLevelRise(fromDB: Double, after wait: Double) {
        levelRiseTimer?.invalidate()
        levelRiseHeld = false
        levelRiseEndsAfterRestart = false
        // Never quieter than -20 dB, however much was taken off.
        let from = max(-20, fromDB)
        let start = Date()
        engine.setFadeVolume(Self.levelRise(fromDB: from, at: 0, wait: wait))
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let level = Self.levelRise(fromDB: from, at: Date().timeIntervalSince(start), wait: wait)
            self.engine.setFadeVolume(level)
            if level >= 1 { self.endLevelRise() }
        }
        RunLoop.main.add(t, forMode: .common)
        levelRiseTimer = t
    }

    /// Ends a rise at the full level (also when the sleep timer takes over the level). Call it after the engine
    /// call that makes the rise end (pause, start of another song): the engine's queue keeps that order, so the
    /// full level is never heard before the change.
    private func endLevelRise() {
        guard levelRiseTimer != nil || levelRiseHeld else { return }
        levelRiseTimer?.invalidate()
        levelRiseTimer = nil
        levelRiseHeld = false
        levelRiseEndsAfterRestart = false
        engine.setFadeVolume(1)
    }

    /// Stops a rise where it is, without changing the level. True when one was going.
    private func holdLevelRise() -> Bool {
        guard let timer = levelRiseTimer else { return levelRiseHeld }
        timer.invalidate()
        levelRiseTimer = nil
        levelRiseHeld = true
        return true
    }

    /// Tests: a rise is going or held.
    var isLevelRiseActive: Bool { levelRiseTimer != nil || levelRiseHeld }

    /// Tests: the audio engine, to read the order of its calls.
    var engineForTests: PlaybackEngine { engine }

    /// The song needs a restart when it would now be played another way than it was started.
    static func settingsChangeNeedsRestart(started: PlaybackChoice?, now: PlaybackChoice,
                                                       playsOnThisDevice: Bool) -> Bool {
        guard playsOnThisDevice, let started else { return false }
        return !started.playsTheSame(as: now)
    }

    /// Call when what the output is changes (for example "this is a Bluetooth transmitter"):
    /// the current track restarts where it is, with the new rate, DoP and gain decisions.
    func outputSettingsChanged() {
        engine.updateProcessing(currentProcessing())
        scheduleRestart(keepPlaying: nil)
    }

    /// EQ and gain settings for the output in use: a headphone profile set for this output wins.
    private func currentProcessing() -> ProcessingSettings {
        settings.processing(forOutputUID: AudioSessionManager.outputUID)
    }

    // MARK: - Upcoming track decisions

    private func refreshUpcoming() {
        cachedUpcoming = nil
        guard let token = currentToken else { return }
        engine.setUpcoming(upcomingAfterCurrent(token: token))
    }

    private func nextEntryAfterCurrent() -> QueueEntry? {
        indexAfterCurrent().map { queue[$0] }
    }

    /// The queue position that plays after the current one (repeat one: the same one; repeat all: wraps around).
    private func indexAfterCurrent() -> Int? {
        guard let currentIndex, queue.indices.contains(currentIndex) else { return nil }
        if settings.repeatMode == .one { return currentIndex }
        if currentIndex + 1 < queue.count { return currentIndex + 1 }
        if settings.repeatMode == .all { return 0 }
        return nil
    }

    /// Keeps the same token for the same decision, so the engine never plays a track twice by mistake.
    private func upcomingAfterCurrent(token: UUID) -> UpcomingTrack? {
        // Sleep timer set to the end of this song: nothing follows, so playback stops when it ends.
        guard !sleepAtTrackEnd, let entry = nextEntryAfterCurrent() else { return nil }
        let key = "\(token)>\(entry.id)"
        if let cachedUpcoming, cachedUpcoming.key == key { return cachedUpcoming.track }
        let up = makeUpcoming(entry, after: token)
        cachedUpcoming = (key, up)
        return up
    }

    /// Not private so the bit-perfect test can take the same source and gain the player would.
    func makeUpcoming(_ entry: QueueEntry, after: UUID?) -> UpcomingTrack {
        let track = entry.track
        let url = track.url
        let dsd = settings.dsd
        let isDSD = track.isDSD
        let kind = AudioSessionManager.outputKind
        // DoP requires an external >= 176.4 kHz DAC (never Bluetooth transmitters or 48 kHz USB-C EarPods/adapters).
        let dsdGain = isDSD ? dsdGainDB(for: track) : nil
        let rg = replayGain(for: track)
        let headroom = wirelessHeadroom(for: track, replayGain: rg, kind: kind)
        let choice = PlayerController.playbackChoice(for: track, settings: settings, kind: kind,
                                                     canTryDoP: AudioSessionManager.canTryDoP,
                                                     canUseHighRates: AudioSessionManager.canUseHighRates,
                                                     gain: rg * headroom.gain, dsdGainDB: dsdGain)
        let wantsDoP = choice.wantsDoP
        let dsdTarget = choice.dsdTargetRate ?? 0
        let pcmRate = choice.fallbackRate
        let desired = choice.desiredRate
        let cueStart = track.cueStart
        let cueEnd = track.cueEnd

        return UpcomingTrack(
            token: UUID(),
            entryID: entry.id,
            desiredRate: desired > 0 ? desired : 0,
            fallbackRate: pcmRate,
            wantsDoP: wantsDoP,
            gain: rg * headroom.gain,
            replayGainApplied: rg != 1,
            headroomDB: headroom.gain < 1 ? 20 * log10(headroom.gain) : 0,
            headroomEstimated: headroom.estimated,
            headroomEnabled: settings.wirelessHeadroom && kind.isLossyWireless,
            dsdGainDB: dsdGain,
            dsdGainIsAuto: isDSD && settings.dsdAutoGain,
            makeSource: { outputRate, outputChannels, allowDoP in
                var base: PCMSource
                if isDSD {
                    if wantsDoP && allowDoP {
                        base = try DecoderPCMSource.dop(url: url)
                    } else {
                        base = try DSDPCMSource(url: url, targetRate: dsdTarget, gainDB: dsdGain ?? dsd.gainDB,
                                                ultrasonicFilter: dsd.ultrasonicFilter)
                    }
                } else {
                    if CompressedWAVCheck.isDTS(url) {
                        // DTS CD rip: decode the DTS stream in the app (bundled FFmpeg), never play it as PCM hiss.
                        do { base = try DTSPCMSource(url: url) } catch { throw PCMSourceError.dtsInWAV }
                    } else {
                        base = try DecoderPCMSource(decoder: try AudioDecoder(url: url))
                    }
                }
                if let cueStart {
                    base = try RegionSource(inner: base, start: cueStart, end: cueEnd)
                }
                if !base.isDoP && base.format.channelCount > 2 && outputChannels == 2 {
                    base = try StereoDownmixSource(inner: base)
                }
                if base.isDoP || outputRate <= 0 || abs(base.format.sampleRate - outputRate) < 0.5 {
                    return base
                }
                return try ResamplingSource(inner: base, outputRate: outputRate)
            }
        )
    }

    /// How `track` plays on `kind` with the settings as they are now. `gain` is ReplayGain and headroom together.
    static func playbackChoice(for track: Track, settings: AppSettings, kind: OutputKind, canTryDoP: Bool,
                               canUseHighRates: Bool, gain: Float, dsdGainDB: Double?) -> PlaybackChoice {
        let isDSD = track.isDSD
        // DoP requires an external >= 176.4 kHz DAC (never Bluetooth transmitters or 48 kHz USB-C EarPods/adapters).
        let wantsDoP = isDSD && settings.dsdMode == .dop && canTryDoP
        let dsdTarget = dsdTargetRate(settings: settings, kind: kind, canUseHighRates: canUseHighRates)
        // Upsampling (if chosen) asks the DAC for a higher rate; the resampler fills the gap.
        let pcmRate = isDSD ? dsdPCMRate(dsdRate: track.sampleRate, target: dsdTarget)
            : pcmTargetRate(for: track, settings: settings, kind: kind)
        return PlaybackChoice(
            desiredRate: wantsDoP ? track.sampleRate / 16 : pcmRate,
            fallbackRate: pcmRate,
            wantsDoP: wantsDoP,
            gain: gain,
            dsdGainDB: isDSD ? dsdGainDB : nil,
            dsdTargetRate: isDSD ? dsdTarget : nil,
            ultrasonicFilter: isDSD ? settings.dsdUltrasonicFilter : nil,
            matchSampleRate: settings.activeMatchSampleRate)
    }

    /// The same choice the player makes when it starts `track` now.
    private func playbackChoice(for track: Track) -> PlaybackChoice {
        let kind = AudioSessionManager.outputKind
        let rg = replayGain(for: track)
        let headroom = wirelessHeadroom(for: track, replayGain: rg, kind: kind)
        return Self.playbackChoice(for: track, settings: settings, kind: kind,
                                   canTryDoP: AudioSessionManager.canTryDoP,
                                   canUseHighRates: AudioSessionManager.canUseHighRates,
                                   gain: rg * headroom.gain, dsdGainDB: track.isDSD ? dsdGainDB(for: track) : nil)
    }

    /// Output rate for a PCM file, including the Auto upsampling choice.
    static func pcmTargetRate(for track: Track, settings: AppSettings,
                              kind: OutputKind = AudioSessionManager.outputKind) -> Double {
        // A Bluetooth transmitter re-encodes anyway: send the file's own rate, never upsample.
        if kind == .bluetoothTransmitter { return track.sampleRate }
        let mode = settings.activeUpsampleMode
        guard mode == .auto else {
            return mode.targetRate(for: track.sampleRate, maxRate: settings.upsampleMaxRate)
        }
        return autoUpsampleMode(for: track, isUSB: kind.supportsHighRates)
            .targetRate(for: track.sampleRate, maxRate: settings.upsampleMaxRate)
    }

    /// PCM rate DSD is converted to:
    /// - External USB DAC / Mac high-rate output: user's chosen DSD PCM rate (88.2 / 176.4 / 352.8 kHz).
    /// - USB Bluetooth LDAC transmitter: at most 88.2 kHz (fits inside LDAC 96 kHz).
    /// - Mac speakers that run above 48 kHz (`canUseHighRates`, up to 96 kHz): at most 88.2 kHz.
    /// - 48 kHz-capped endpoints (Apple USB-C EarPods, iPhone speaker, Bluetooth): 44.1 kHz integer decimation
    ///   (avoids decoding ultrasonic 176.4 kHz intermediate buffers that immediately get resampled down).
    static func dsdTargetRate(settings: AppSettings, kind: OutputKind, canUseHighRates: Bool = false) -> Double {
        if kind == .bluetoothTransmitter { return min(settings.dsdPCMRate, 88_200) }
        if !kind.supportsHighRates { return canUseHighRates ? min(settings.dsdPCMRate, 88_200) : 44_100 }
        return settings.dsdPCMRate
    }

    /// What Auto does:
    /// - Not a USB DAC (speaker, AirPods, AirPlay, iPhone Mirroring): no upsampling, the output is 48 kHz anyway.
    /// - Hi-res file (88.2 kHz and up): untouched, bit-perfect.
    /// - CD-quality lossless (44.1 / 48 kHz): 4x (176.4 / 192 kHz), so the app's linear-phase converter
    ///   does the steep filtering instead of the DAC's built-in filter.
    /// - Lossy (MP3, AAC...): 2x, a gentle step; there is no extra detail to preserve.
    static func autoUpsampleMode(for track: Track, isUSB: Bool) -> UpsampleMode {
        guard isUSB, !track.isDSD, track.sampleRate > 0 else { return .off }
        if track.sampleRate >= 88_200 { return .off }
        return track.isLossless ? .x4 : .x2
    }

    /// Plain-language advice for the current file and output.
    func recommendations(for track: Track) -> [String] {
        var tips: [String] = []
        let s = status
        if !s.outputKind.note.isEmpty { tips.append("\(s.outputKind.label): \(s.outputKind.note)") }
        if s.isBluetooth {
            tips.append("For lossless, use a wired USB-C DAC, or AirPods Max with the USB-C cable. For LDAC on headphones that support it, such as Sony's, plug a USB-C LDAC transmitter into the \(AudioSessionManager.deviceWord).")
        } else if s.isTransmitter {
            tips.append("If the transmitter has a quality setting, choose its highest (for LDAC, 990 kbps). Your headphones must support the same codec.")
        } else if !s.outputKind.supportsHighRates && (track.isHiRes || track.isDSD) {
            tips.append("Plug in a USB DAC for this file's full resolution. This output runs at \(Track.rateString(s.outputRate)).")
        }
        if track.isDSD {
            if s.isTransmitter {
                let rate = PlayerController.dsdPCMRate(dsdRate: track.sampleRate,
                                                       target: PlayerController.dsdTargetRate(settings: settings, kind: .bluetoothTransmitter))
                tips.append("DSD is converted to \(Track.rateString(rate)) PCM for the transmitter. DoP is never sent to a Bluetooth transmitter, because it would play as loud noise.")
            } else if s.outputKind == .usbDAC && settings.dsdMode == .pcm {
                tips.append("DSD file on a USB DAC: if your DAC supports DSD, try Settings > Advanced > DSD Playback > DoP for native DSD (start at low volume).")
            } else if s.isDoP {
                tips.append("Native DSD via DoP: the best possible path for this file.")
            } else {
                let target = PlayerController.dsdTargetRate(settings: settings, kind: s.outputKind,
                                                            canUseHighRates: AudioSessionManager.canUseHighRates)
                let rate = PlayerController.dsdPCMRate(dsdRate: track.sampleRate, target: target)
                var line = "DSD is converted to \(Track.rateString(rate)) PCM."
                if s.dsdUltrasonicFiltered { line += " The 50 kHz Scarlet Book filter trims ultrasonic noise above 50 kHz." }
                if s.outputKind.supportsHighRates { line += " 176.4 kHz is a good balance; 352.8 kHz if your DAC supports it." }
                tips.append(line)
            }
        } else if s.isTransmitter {
            tips.append("Upsampling is skipped for a transmitter: it gets the file's own rate, and its codec sets the final rate.")
        } else if track.sampleRate >= 88_200 {
            tips.append("Hi-res file: best played untouched (bit-perfect). Auto upsampling leaves it alone.")
        } else if track.isLossless {
            tips.append("CD-quality lossless: Auto upsamples 4× to \(Track.rateString(UpsampleMode.x4.targetRate(for: track.sampleRate, maxRate: settings.upsampleMaxRate))) on a USB DAC. Choose Off for bit-perfect.")
        } else {
            tips.append("Lossy file (\(track.formatShortName)): quality is set by the encoding. Auto uses gentle 2× upsampling on a USB DAC.")
        }
        if s.eqActive {
            let name = s.eqName.isEmpty ? "" : " (\(s.eqName))"
            tips.append("EQ is on\(name), so playback is not bit-perfect. That's fine if you like the sound. Pure Sound pauses it.")
        }
        if s.loudnessActive {
            tips.append("Adaptive Loudness (ISO 226:2023, ~\(s.loudnessPhon) phon) is lifting deep bass and top treble for quiet listening on these headphones. Turn the \(AudioSessionManager.deviceWord) volume above 85% or turn on Pure Sound for flat response.")
        }
        if !s.decodedCodec.isEmpty {
            tips.append("This WAV holds \(s.decodedCodec) surround from a DTS CD. The app decodes it to PCM (lossy DTS, so never bit-perfect).")
        }
        if s.downmixedFromChannels > 2 {
            tips.append("This \(s.downmixedFromChannels)-channel file is safely folded down to stereo with headroom scaling so surround sums never clip.")
        }
        if s.replayGainApplied { tips.append("Equal Loudness (ReplayGain) is changing the level, so playback is not bit-perfect.") }
        if s.headroomDB < 0 {
            let basis = s.headroomEstimated
                ? " Peak wasn't tagged yet, so true peak is being measured in the background for upcoming tracks."
                : ""
            tips.append(String(format: "Wireless headroom lowers this track by %.1f dB, leaving room for the Bluetooth codec so it is less likely to clip. You can turn it off in Settings > Advanced.", -s.headroomDB) + basis)
        }
        if s.volumeBelowMax && s.isTransmitter {
            tips.append("With the \(AudioSessionManager.deviceWord) volume below max, iOS may scale the samples before the transmitter. The Bluetooth codec is lossy anyway, so a comfortable volume is fine. Turn the headphones down before turning the \(AudioSessionManager.deviceWord) up.")
        } else if s.volumeBelowMax && s.outputKind != .usbDAC && !s.isDoP {
            tips.append("\(AudioSessionManager.deviceWord) volume is below max, so \(AudioSessionManager.systemWord) scales the samples and the badge says not bit-perfect. On speakers, wired earphones or AirPods Max that is normal and still lossless: keep a comfortable volume.")
        }
        if s.outputKind == .usbDAC { tips.append("Keep the \(AudioSessionManager.deviceWord) volume at maximum and set the level on your DAC/amp.") }
        return tips
    }

    /// Same rate choice as `DSDPCMSource`: DSD rate / 8, halved until it is at most the target.
    static func dsdPCMRate(dsdRate: Double, target: Double) -> Double {
        guard dsdRate > 0 else { return target }
        var rate = dsdRate / 8
        var stages = 0
        while rate > target * 1.01 && stages < 6 {
            rate /= 2
            stages += 1
        }
        return rate
    }

    /// Level factor before a lossy Bluetooth codec. Apple advises at least 1 dB of headroom for its AAC encoder,
    /// so a track whose peak would sit above -1 dBFS is lowered until it sits there. Tracks already below are
    /// left alone, and ReplayGain's gain is counted first, so the two don't stack. (1, false) on wired/USB DACs.
    func wirelessHeadroom(for track: Track, replayGain rg: Float, kind: OutputKind) -> (gain: Float, estimated: Bool) {
        guard settings.wirelessHeadroom, kind.isLossyWireless else { return (1, false) }
        let ceiling: Float = 0.891_251  // -1 dBFS
        // Peak tags first, then the loudness scan's measured peak.
        let v = LevelValues(track, dsdGainDB: track.isDSD ? dsdGainDB(for: track) : nil)
        let peak = settings.activeReplayGainMode == .album
            ? (v.albumPeak ?? v.trackPeak)
            : (v.trackPeak ?? v.albumPeak)
        // No peak tag or scan: assume full scale while background scan measures the true peak.
        let known = peak.flatMap { $0 > 0 ? $0 : nil }
        let estimated = (known == nil)
        let level = Float(known ?? 1) * rg
        return (level > ceiling ? ceiling / level : 1, estimated)
    }

    // MARK: - DSD level

    /// DSD to PCM Gain for `track`: the setting, or with Auto one level for the whole album, from its measured peaks.
    func dsdGainDB(for track: Track) -> Double {
        guard settings.dsdAutoGain else { return settings.dsdGainDB }
        // A song streamed from the iPhone: the iPhone chose the level, so every receiver plays it the same.
        if isPlayingDirectRemote { return directRemoteDSDGainDB ?? 0 }
        if let heldDSDGain, heldDSDGain.album == PlayerController.albumKey(track) { return heldDSDGain.gainDB }
        let measured = LoudnessStore.shared.autoDSDGainDB(for: track, album: dsdAlbumInQueue(track),
                                                          skipping: LoudnessScanner.shared.couldNotMeasure)
        // Not measured yet: 0 dB, where even a very loud SACD has room.
        return measured ?? 0
    }

    private static func albumKey(_ track: Track) -> String { "\(track.folderPath)|\(track.displayAlbum)" }

    private func holdDSDGain(_ gainDB: Double?, for track: Track) {
        heldDSDGain = gainDB.map { (PlayerController.albumKey(track), $0) }
    }

    /// The DSD songs of this album in the queue. Just the song itself when there are too many to be one album.
    private func dsdAlbumInQueue(_ track: Track) -> [Track] {
        let key = PlayerController.albumKey(track)
        let songs = queue.map(\.track).filter { $0.isDSD && PlayerController.albumKey($0) == key }
        return songs.isEmpty || songs.count > 60 ? [track] : songs
    }

    /// Auto DSD gain: measures the album playing now and the next song's in the background, once per file.
    private func measureDSDPeaksIfNeeded() {
        guard settings.dsdAutoGain, !isPlayingDirectRemote else { return }
        let songs = [current?.track, nextEntryAfterCurrent()?.track].compactMap { $0 }.filter(\.isDSD)
        guard !songs.isEmpty else { return }
        let missing = (songs + songs.flatMap { dsdAlbumInQueue($0) })
            .filter { LoudnessStore.shared.entry(for: $0, dsdGainDB: 0) == nil }
        guard !missing.isEmpty else { return }
        Task { @MainActor in LoudnessScanner.shared.measureOnDemand(missing) }
    }

    private func handleOnDemandMeasured(_ relativePath: String) {
        guard let next = nextEntryAfterCurrent()?.track else { return }
        if next.relativePath == relativePath {
            refreshUpcoming()
        } else if next.isDSD, settings.dsdAutoGain, let cachedUpcoming,
                  cachedUpcoming.track.dsdGainDB != dsdGainDB(for: next) {
            // The last song of the next album was measured: its level is known now.
            refreshUpcoming()
        }
    }

    private func scheduleOnDemandLoudnessIfNeeded() {
        measureDSDPeaksIfNeeded()
        let needsPeak = settings.wirelessHeadroom && AudioSessionManager.outputKind.isLossyWireless
        let needsGain = settings.activeReplayGainMode != .off
        guard needsPeak || needsGain else { return }
        let candidates = [current?.track, nextEntryAfterCurrent()?.track]
            .compactMap { $0 }
            .filter { track in
                guard LoudnessStore.shared.entry(for: track) == nil else { return false }
                let missingPeak = track.rgTrackPeak == nil && track.rgAlbumPeak == nil
                let missingGain = track.rgTrackGain == nil && track.rgAlbumGain == nil
                return (needsPeak && missingPeak) || (needsGain && missingGain)
            }
        guard !candidates.isEmpty else { return }
        Task { @MainActor in
            LoudnessScanner.shared.measureOnDemand(candidates)
        }
    }

    func replayGain(for track: Track) -> Float {
        let s = settings
        guard s.activeReplayGainMode != .off else { return 1 }
        // ReplayGain tags first; songs without them use the loudness scan, then the Untagged Files level.
        let v = LevelValues(track, dsdGainDB: track.isDSD ? dsdGainDB(for: track) : nil)
        let gainDB: Double?
        let peak: Double?
        if s.activeReplayGainMode == .album {
            gainDB = v.albumGain ?? v.trackGain
            peak = v.albumPeak ?? v.trackPeak
        } else {
            gainDB = v.trackGain ?? v.albumGain
            peak = v.trackPeak ?? v.albumPeak
        }
        var linear = pow(10, ((gainDB ?? s.replayGainFallbackDB) + s.replayGainPreampDB) / 20)
        if s.replayGainPreventClipping, let peak, peak > 0 {
            linear = min(linear, 1 / peak)
        }
        return Float(linear)
    }

    // MARK: - Sleep timer

    /// Pauses after `minutes`. The last 10 seconds fade out in the app (so they are not bit-perfect).
    /// DoP is never faded, because scaling a DoP stream turns it into noise: it just pauses at the end.
    func setSleepTimer(minutes: Int) {
        cancelSleepTimer()
        let end = Date().addingTimeInterval(Double(minutes) * 60)
        sleepTimerEnd = end
        let fadeStart = end.addingTimeInterval(-PlayerController.sleepFadeSeconds)
        let t = Timer(fire: fadeStart, interval: 0, repeats: false) { [weak self] _ in self?.startSleepFade() }
        RunLoop.main.add(t, forMode: .common)
        sleepTimer = t
    }

    /// Pauses when the song playing now ends, with the next song ready to play.
    func setSleepTimerEndOfTrack() {
        cancelSleepTimer()
        sleepAtTrackEnd = true
        refreshUpcoming()
    }

    func cancelSleepTimer() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerEnd = nil
        if sleepAtTrackEnd {
            sleepAtTrackEnd = false
            refreshUpcoming()
        }
        if sleepFading {
            sleepFading = false
            engine.setFadeVolume(1)
        }
    }

    private func startSleepFade() {
        guard let end = sleepTimerEnd else { return }
        // Fired long after its time: the app was asleep while paused, so there is nothing left to stop.
        if Date().timeIntervalSince(end) > 2 {
            cancelSleepTimer()
            return
        }
        endLevelRise()
        sleepTimer?.invalidate()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.sleepFadeStep() }
        RunLoop.main.add(t, forMode: .common)
        sleepTimer = t
    }

    private func sleepFadeStep() {
        guard let end = sleepTimerEnd else { return }
        let remaining = end.timeIntervalSinceNow
        if remaining <= 0 {
            // Pause first; the level goes back to normal after the pause, so nothing is heard at full volume.
            if isPlaying { pause() }
            cancelSleepTimer()
            return
        }
        guard isPlaying, !status.isDoP else { return }
        // Even steps in dB down to -50 dB, which sounds smoother than a straight line.
        let progress = 1 - remaining / PlayerController.sleepFadeSeconds
        engine.setFadeVolume(Float(pow(10, -50 * progress / 20)))
        sleepFading = true
    }

    // MARK: - A-B repeat

    /// First tap sets A, the second sets B and starts repeating the part between them, the third turns it off.
    func tapAB() {
        guard let entry = current else { return }
        switch abState {
        case .off:
            loopA = position
            loopEntryID = entry.id
        case .aSet:
            guard let a = loopA, position > a + 0.5 else {
                // At or before A: start the part from here instead.
                loopA = position
                return
            }
            loopB = position
            startLoopTimer()
            seek(to: a)
        case .looping:
            clearAB()
        }
    }

    func clearAB() {
        loopA = nil
        loopB = nil
        loopEntryID = nil
        loopTimer?.invalidate()
        loopTimer = nil
    }

    private func startLoopTimer() {
        loopTimer?.invalidate()
        let t = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in self?.checkLoop() }
        RunLoop.main.add(t, forMode: .common)
        loopTimer = t
    }

    /// Jumps back to A when playback reaches B (checked about 30 times a second).
    private func checkLoop() {
        guard let a = loopA, let b = loopB, isPlaying, !isSeeking, current?.id == loopEntryID,
              Date().timeIntervalSince(lastLoopJump) > 0.3,
              let snap = engine.snapshot(), snap.token == currentToken, snap.seconds >= b else { return }
        lastLoopJump = Date()
        seek(to: a)
    }

    // MARK: - Play counts

    /// For Most Played: a song counts once it has played for half its length or 4 minutes, whichever comes
    /// first. Skipping ahead doesn't count, and each play counts once.
    private func countListening(_ snap: EngineSnapshot) {
        if snap.token != listenToken {
            listenToken = snap.token
            listenSeconds = 0
            listenLast = snap.seconds
            listenCounted = false
            return
        }
        let step = snap.seconds - listenLast
        listenLast = snap.seconds
        guard isPlaying, !listenCounted, step > 0, step < 1.5 else { return }
        listenSeconds += step
        let needed = snap.duration > 0 ? min(240, snap.duration / 2) : 240
        if listenSeconds >= needed, let entry = queue.first(where: { $0.id == snap.entryID }) {
            listenCounted = true
            PlayStats.shared.recordPlay(of: entry.track.relativePath)
        }
    }

    /// Listening time, for this device's own songs only. A song streamed here from another device is never saved:
    /// the device whose library has it counts it.
    private func countListeningTime(entry: QueueEntry?, at seconds: Double, duration: Double) {
        guard let entry, !isPlayingDirectRemote, !entry.track.relativePath.hasPrefix(Track.directStreamPrefix) else { return }
        let reading = listeningMeter.read(entry: entry.id, at: seconds, duration: duration, playing: isPlaying && !isSeeking)
        if reading.changedSong { listening.saveNow() }
        if reading.seconds > 0 || reading.play {
            listening.add(seconds: reading.seconds, plays: reading.play ? 1 : 0, song: entry.track.relativePath)
        }
    }

    // MARK: - Engine events

    private func handleDrain(_ reason: DrainReason) {
        switch reason {
        case .endOfQueue:
            engine.stop()
            currentToken = nil
            isPlaying = false
            position = 0
            syncBackgroundStandby(activePlaybackRunning: false)
            if isPlayingDirectRemote, let sid = directRemoteStreamID {
                updateReceiverSleepGuard()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.companion.receiverSongEnded(streamID: sid)
                    self.companion.sendMacPlaybackState(from: self)
                }
                updateNowPlayingLocalOnly()
                return
            }
            if sleepAtTrackEnd {
                // Sleep timer "end of this song": stopped here, with the next song ready to play.
                sleepAtTrackEnd = false
                if let next = indexAfterCurrent() {
                    currentIndex = next
                    duration = queue[next].track.duration
                }
            }
            // Finished: stay on the last track, stopped. Play starts it again.
            updateNowPlaying()
        case .reconfigure(let up):
            guard let index = queue.firstIndex(where: { $0.id == up.entryID }) else {
                engine.stop()
                currentToken = nil
                isPlaying = false
                syncBackgroundStandby(activePlaybackRunning: false)
                return
            }
            currentIndex = index
            currentToken = up.token
            cachedUpcoming = nil
            position = 0
            duration = queue[index].track.duration
            holdDSDGain(up.dsdGainDB, for: queue[index].track)
            syncBackgroundStandby(activePlaybackRunning: isPlaying)
            engine.updateProcessing(currentProcessing())
            engine.start(up, at: 0, upcoming: upcomingAfterCurrent(token: up.token),
                         paused: !isPlaying, matchSampleRate: settings.activeMatchSampleRate)
            updateNowPlaying()
        }
    }

    private func handleError(_ error: Error) {
        lastDirectStateSendTime = 0
        let isTransientOutput = PlaybackEngine.isTransientOutputStartError(error)
        lastErrorIsOutputRouteIssue = isTransientOutput
        if !engine.hasActiveGraph {
            currentToken = nil
            pendingDirectSync = nil
        }
        if isTransientOutput {
            errorMessage = "\(current?.track.displayTitle ?? "Playback"): Audio output switched or disconnected (e.g., AirPods switching between devices). Tap Retry Playback to continue."
        } else {
            errorMessage = "\(current?.track.displayTitle ?? "Track"): \(error.localizedDescription)"
        }
        consecutiveFailures += 1
        // Skip unplayable files, but never skip tracks on transient audio-output errors or loop forever.
        if !isTransientOutput, consecutiveFailures < max(3, queue.count), let currentIndex, currentIndex + 1 < queue.count {
            self.currentIndex = currentIndex + 1
            startCurrent(at: 0, paused: !isPlaying)
        } else {
            isPlaying = false
            syncBackgroundStandby(activePlaybackRunning: false)
            updateNowPlayingLocalOnly()
            if isPlayingDirectRemote {
                let _: Task<Void, Never> = Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.companion.sendMacPlaybackState(from: self)
                }
            }
        }
    }

    /// 1-tap recovery from playback error alert/banner.
    func retryCurrentTrack() {
        errorMessage = nil
        lastErrorIsOutputRouteIssue = false
        consecutiveFailures = 0
        guard current != nil else { return }
        if isPlayingDirectRemote {
            let _: Task<Void, Never> = Task { @MainActor [weak self] in
                guard let self else { return }
                if self.companion.isConnectedToPeer,
                   self.companion.remoteSnapshot?.isMultiRoom == true {
                    self.companion.sendRemoteCommand(.resyncMultiRoom)
                } else {
                    self.startCurrent(at: self.position, paused: false)
                }
            }
            return
        }
        startCurrent(at: position, paused: false)
    }

    private func updateReceiverSleepGuard() {
        #if targetEnvironment(macCatalyst)
        let hold = CompanionSyncService.shouldHoldReceiverSleepGuard(
            isReceiver: true, // a Mac is always a Hi-Res Connect receiver
            isPlayingDirectRemote: isPlayingDirectRemote,
            isPlaying: isPlaying
        )
        if hold, receiverSleepActivity == nil {
            receiverSleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled],
                reason: "Playing Hi-Res Connect audio from iPhone"
            )
        } else if !hold, let activity = receiverSleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            receiverSleepActivity = nil
        }
        #endif
    }

    private func startTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        if isPlaying, CFAbsoluteTimeGetCurrent() - lastPlaceSave >= Self.placeSaveSeconds { saveQueueNow() }
        // When streaming via Hi-Res Connect to Mac, Mac pushes authoritative progress updates.
        guard !isDirectMacOutput else {
            // Played on a receiver, but the song is this device's own: it counts here.
            countListeningTime(entry: current, at: position, duration: duration)
            return
        }
        // A-B repeat belongs to one song: a different song clears it.
        if loopA != nil, current?.id != loopEntryID { clearAB() }
        guard let snap = engine.snapshot() else { return }
        if snap.token != currentToken {
            // Gapless advance to the next track happened. A rise of the song before ends: this one has its own level.
            endLevelRise()
            currentToken = snap.token
            if let index = queue.firstIndex(where: { $0.id == snap.entryID }) {
                currentIndex = index
                holdDSDGain(snap.status.dsdGainDB, for: queue[index].track)
            }
            consecutiveFailures = 0
            cachedUpcoming = nil
            engine.setUpcoming(upcomingAfterCurrent(token: snap.token))
            nowPlayingArtworkKey = nil
            updateNowPlaying()
            scheduleOnDemandLoudnessIfNeeded()
            if sleepAtTrackEnd {
                // The sleep timer was set to the end of the song after the next one was already queued:
                // stop right at the start of the next one instead.
                sleepAtTrackEnd = false
                pause()
                seek(to: 0)
                refreshUpcoming()
            }
        } else if isPlaying {
            consecutiveFailures = 0
            if errorMessage != nil {
                errorMessage = nil
                lastErrorIsOutputRouteIssue = false
            }
        }
        countListening(snap)
        countListeningTime(entry: queue.first { $0.id == snap.entryID }, at: snap.seconds, duration: snap.duration)
        outputLatency = engine.outputLatency()
        if !isSeeking { position = snap.seconds }
        if snap.duration > 0 { duration = snap.duration }
        var live = snap.status
        live.volumeBelowMax = AudioSessionManager.volumeBelowMax
        live.levelRising = levelRiseTimer != nil || levelRiseHeld
        // Polled with the rest, so switching it in Control Center shows within a quarter second.
        live.spatialAudio = AudioSessionManager.isSpatialAudioOn
        if status != live { status = live }
        if settings.activeAdaptiveLoudness { engine.updateProcessing(currentProcessing()) }
        announceBitPerfectIfNeeded(snap.token, live)
        updateReceiverSleepGuard()
        if isPlayingDirectRemote {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastDirectStateSendTime >= 1.0 {
                lastDirectStateSendTime = now
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.companion.sendMacPlaybackState(from: self)
                }
            }
        }
        if Int(position * 4) % 8 == 0 { updateElapsedOnly() }
    }

    /// What the bit-perfect banner is about: the output, and whether it gets the file untouched (and how).
    struct BannerState: Equatable {
        enum Path: Equatable { case notBitPerfect, bitPerfect, dop, toTransmitter }
        var route: String
        var path: Path

        init(_ s: OutputStatus) {
            route = s.routeName
            path = s.isDoP ? .dop : (s.isBitPerfect ? .bitPerfect : (s.isBitPerfectToTransmitter ? .toTransmitter : .notBitPerfect))
        }
    }

    /// The banner shows when the output or its bit-perfect / DoP state changed since the last song, not for each song.
    static func bannerAnnounces(previous: BannerState?, now: BannerState) -> Bool {
        now != previous && now.path != .notBitPerfect
    }

    /// Once per track: tell the user when the DAC starts receiving the file untouched (only when that changed).
    private func announceBitPerfectIfNeeded(_ token: UUID, _ s: OutputStatus) {
        guard isPlaying, bannerToken != token, s.outputRate > 0 else { return }
        let state = BannerState(s)
        let changed = Self.bannerAnnounces(previous: lastBannerState, now: state)
        lastBannerState = state
        let text: String
        let kind: BannerKind
        if s.isDoP && s.volumeBelowMax {
            // Shown even with the bit-perfect banner off: digital volume on a DoP stream turns it into noise.
            text = "DoP: turn the \(AudioSessionManager.deviceWord) volume to max and set the level on your DAC"
            kind = .warning
        } else if !settings.bitPerfectAlert || !changed {
            bannerToken = token
            return
        } else if s.isDoP {
            text = "Native DSD · DoP to \(s.routeName)"
            kind = .bitPerfect
        } else if s.isBitPerfect {
            text = "Bit-perfect · \(Track.rateString(s.outputRate)) to \(s.routeName)"
            kind = .bitPerfect
        } else if s.isBitPerfectToTransmitter {
            text = "Bit-perfect to \(s.routeName) · then lossy Bluetooth"
            kind = .transmitter
        } else {
            return
        }
        bannerToken = token
        bannerKind = kind
        #if !targetEnvironment(macCatalyst)
        UINotificationFeedbackGenerator().notificationOccurred(kind == .warning ? .warning : .success)
        #endif
        bitPerfectBanner = text
        bannerWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.bitPerfectBanner = nil }
        bannerWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }

    // MARK: - Audio session events

    private func observeSession() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let info = note.userInfo,
                  let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .began {
                self.notifyBackgroundStandbyInterruptionBegan()
                if !self.isDirectMacOutput {
                    self.isPlaying = false
                    self.updateNowPlaying()
                }
            } else {
                let opts = AVAudioSession.InterruptionOptions(rawValue: info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                if !self.isDirectMacOutput && opts.contains(.shouldResume) {
                    self.scheduleRestart(keepPlaying: true)
                }
            }
        }
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            // Any output change, including one picked in Control Center: screens redraw, and the EQ profile
            // set for the new output (or none) applies at once.
            self.routeRevision += 1
            self.engine.updateProcessing(self.currentProcessing())
            let _: Task<Void, Never> = Task { @MainActor [weak self] in
                guard let self else { return }
                if CompanionSyncService.isReceiverDevice {
                    self.companion.sendReceiverRouteInfo()
                }
                if self.isPlayingDirectRemote {
                    self.companion.sendMacPlaybackState(from: self)
                } else {
                    self.companion.broadcastCurrentState(from: self)
                }
            }
            switch reason {
            case .oldDeviceUnavailable:
                // Headphones / DAC unplugged: pause, like every music app should.
                AudioSessionManager.forgetRateRetries()
                self.scheduleRestart(keepPlaying: false)
            case .newDeviceAvailable:
                // DAC plugged in: rebuild at the DAC's best rate.
                AudioSessionManager.forgetRateRetries()
                self.scheduleRestart(keepPlaying: nil)
            #if targetEnvironment(macCatalyst)
            case .unknown:
                if self.isPlaying {
                    self.scheduleRestart(keepPlaying: nil)
                }
            #endif
            default:
                break
            }
        }
        nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            AudioSessionManager.configure()
            AudioSessionManager.forgetRateRetries()
            self?.routeRevision += 1
            self?.scheduleRestart(keepPlaying: false)
        }
    }

    private func syncBackgroundStandby(activePlaybackRunning: Bool) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                BackgroundStandbyAudio.shared.setActivePlaybackRunning(activePlaybackRunning)
            }
        } else {
            Task { @MainActor in
                BackgroundStandbyAudio.shared.setActivePlaybackRunning(activePlaybackRunning)
            }
        }
    }

    private func notifyBackgroundStandbyInterruptionBegan() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                BackgroundStandbyAudio.shared.handleInterruptionBegan()
            }
        } else {
            Task { @MainActor in
                BackgroundStandbyAudio.shared.handleInterruptionBegan()
            }
        }
    }

    private func syncRemoteCastingKeepAlive(_ active: Bool) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                BackgroundStandbyAudio.shared.setRemoteCastingActive(active)
            }
        } else {
            Task { @MainActor in
                BackgroundStandbyAudio.shared.setRemoteCastingActive(active)
            }
        }
    }

    private func syncRemoteReceivingSession(_ active: Bool) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                BackgroundStandbyAudio.shared.setRemoteReceivingSessionActive(active)
            }
        } else {
            Task { @MainActor in
                BackgroundStandbyAudio.shared.setRemoteReceivingSessionActive(active)
            }
        }
    }

    /// Rebuilds the audio graph at the current position (after route or hardware changes).
    private func scheduleRestart(keepPlaying: Bool?) {
        guard current != nil, (currentToken != nil || (keepPlaying ?? isPlaying)) else { return }
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.current != nil else { return }
            let play = keepPlaying ?? self.isPlaying
            let shouldResyncMultiRoom = play && self.isPlayingDirectRemote && !AudioSessionManager.isBluetoothOutput
            self.startCurrent(at: self.position, paused: !play)
            if self.levelRiseEndsAfterRestart { self.endLevelRise() }
            if shouldResyncMultiRoom {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, self.isPlaying, self.isPlayingDirectRemote, !AudioSessionManager.isBluetoothOutput else { return }
                    let _: Task<Void, Never> = Task { @MainActor in
                        if self.companion.isConnectedToPeer,
                           self.companion.remoteSnapshot?.isMultiRoom == true {
                            self.companion.sendRemoteCommand(.resyncMultiRoom)
                        }
                    }
                }
            }
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    // MARK: - Lock screen & Control Center

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in self?.resume(); return .success }
        c.pauseCommand.addTarget { [weak self] _ in self?.pause(); return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in self?.togglePlayPause(); return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in self?.next(); return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in self?.previous(); return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.seek(to: e.positionTime)
            return .success
        }
    }

    // MARK: Covers

    /// The queue with each song's artwork key as the library has it now; nil when nothing changed.
    /// Entries keep their ids, and songs the library doesn't know (streamed, removed) are left alone.
    static func entriesWithLibraryArtwork(_ entries: [QueueEntry], lookup: (Track) -> Track?) -> [QueueEntry]? {
        var changed = false
        let updated = entries.map { entry -> QueueEntry in
            guard let known = lookup(entry.track), known.artworkKey != entry.track.artworkKey else { return entry }
            changed = true
            var track = entry.track
            track.artworkKey = known.artworkKey
            return QueueEntry(id: entry.id, track: track)
        }
        return changed ? updated : nil
    }

    /// A cover was added or removed: the queue (and the song playing now) show it at once.
    /// Playback, its position and the song prepared next are not touched.
    func refreshArtwork(from library: LibraryStore) {
        let lookup: (Track) -> Track? = { library.track(atRelativePath: $0.relativePath) }
        let before = current?.track.artworkKey
        if let updated = Self.entriesWithLibraryArtwork(queue, lookup: lookup) { queue = updated }
        if let updated = Self.entriesWithLibraryArtwork(unshuffled, lookup: lookup) { unshuffled = updated }
        // Lock Screen, Control Center and the connected Macs and iPads get the new picture.
        if current != nil, current?.track.artworkKey != before { updateNowPlaying() }
    }

    private func updateNowPlaying() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.companion.broadcastCurrentState(from: self)
        }
        updateNowPlayingLocalOnly()
    }

    private func updateNowPlayingLocalOnly() {
        guard let track = current?.track else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        let key = track.artworkKey
        let dur = duration
        let pos = position
        let playing = isPlaying
        let prevKey = nowPlayingArtworkKey
        let prevArt = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork]
        var fullInfo: [String: Any] = [
            MPMediaItemPropertyTitle: track.displayTitle,
            MPMediaItemPropertyArtist: track.displayArtist,
            MPMediaItemPropertyAlbumTitle: track.displayAlbum,
            MPMediaItemPropertyPlaybackDuration: dur,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: pos,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
        ]
        if prevKey == key, let prevArt {
            fullInfo[MPMediaItemPropertyArtwork] = prevArt
        }
        nowPlayingArtworkKey = key
        MPNowPlayingInfoCenter.default().nowPlayingInfo = fullInfo

        // Decode 600 px Lock Screen artwork off the Main Thread once per artwork key change.
        if let key, prevKey != key || prevArt == nil {
            Task { @MainActor [weak self] in
                let image = await Task.detached(priority: .utility) {
                    ArtworkStore.shared.image(for: key, maxPixels: 600)
                }.value
                guard let image, let self, self.nowPlayingArtworkKey == key,
                      var currentInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
                currentInfo[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                MPNowPlayingInfoCenter.default().nowPlayingInfo = currentInfo
            }
        }
    }

    private func updateElapsedOnly() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.companion.broadcastCurrentState(from: self)
        }
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

/// What the output settings decide for one song on one output. Two equal choices play the song the same way.
struct PlaybackChoice: Equatable {
    var desiredRate: Double
    var fallbackRate: Double
    var wantsDoP: Bool
    /// ReplayGain and wireless headroom together (linear).
    var gain: Float
    /// DSD songs only (nil for PCM).
    var dsdGainDB: Double?
    var dsdTargetRate: Double?
    var ultrasonicFilter: Bool?
    var matchSampleRate: Bool

    /// Equal, with a level difference under 0.01 dB counted as none.
    func playsTheSame(as other: PlaybackChoice) -> Bool {
        var a = self, b = other
        let levelMoved = a.gain > 0 && b.gain > 0 ? abs(20 * log10(a.gain / b.gain)) >= 0.01 : a.gain != b.gain
        a.gain = 0; b.gain = 0
        return a == b && !levelMoved
    }
}
