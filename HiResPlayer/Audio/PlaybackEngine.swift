import Accelerate
import AVFoundation
import Darwin

/// What the player should do next. Created by `PlayerController` on the main thread,
/// consumed by `PlaybackEngine` on its audio queue.
struct UpcomingTrack {
    /// Unique per decision (a repeated track gets a new token).
    let token: UUID
    /// Queue entry this track belongs to.
    let entryID: UUID
    /// Output rate wanted for this track (0 = do not change the hardware rate).
    let desiredRate: Double
    /// Rate to ask for if DoP turns out to be impossible (DSD converted to PCM).
    let fallbackRate: Double
    let wantsDoP: Bool
    /// Linear gain applied while decoding (ReplayGain and wireless headroom together). 1 = untouched.
    let gain: Float
    /// ReplayGain changes the level (part of `gain`).
    let replayGainApplied: Bool
    /// Level taken off before a lossy Bluetooth codec, in dB (0 or negative; part of `gain`).
    let headroomDB: Float
    /// True when the wireless headroom had to assume full-scale 0 dBFS while true peak is measured in the background.
    let headroomEstimated: Bool
    /// True when Wireless Headroom is turned on for the current wireless output.
    let headroomEnabled: Bool
    /// DSD to PCM Gain for this track, in dB (nil for files that aren't DSD), and whether Auto chose it.
    var dsdGainDB: Double? = nil
    var dsdGainIsAuto = false
    /// Builds a fresh source at `outputRate` and `outputChannels`. `allowDoP` is false when the DAC cannot take DoP.
    let makeSource: (_ outputRate: Double, _ outputChannels: AVAudioChannelCount, _ allowDoP: Bool) throws -> PCMSource
}

/// Describes what the DAC is receiving right now.
struct OutputStatus: Equatable {
    var nativeRate: Double = 0
    var outputRate: Double = 0
    var isDoP = false
    var isDSDConversion = false
    var dsdUltrasonicFiltered = false
    /// Gain used when DSD is converted to PCM, in dB (nil when it isn't), and whether Auto chose it.
    var dsdGainDB: Double?
    var dsdGainIsAuto = false
    var downmixedFromChannels = 0
    /// Compressed codec decoded in the app (for example "DTS-ES 6.1"); empty for PCM / DSD.
    var decodedCodec = ""
    var resampledByApp = false
    var resampledBySystem = false
    /// The app asked for a higher rate than the song's own (upsampling). False when it only converts to the rate
    /// the output runs at.
    var upsampleRequested = false
    var eqActive = false
    /// Name of the EQ in use: a preset, or a headphone profile.
    var eqName = ""
    /// True when ISO 226:2023 adaptive loudness compensation is active at the current low listening volume.
    var loudnessActive = false
    var loudnessPhon = 0
    /// Any level change (ReplayGain or wireless headroom).
    var gainApplied = false
    var replayGainApplied = false
    /// Level taken off before a lossy Bluetooth codec, in dB (0 = none).
    var headroomDB: Float = 0
    var headroomEstimated = false
    var headroomEnabled = false
    var routeName = ""
    var isUSB = false
    /// AirPods and other Bluetooth headphones: iOS re-encodes to AAC, so never lossless.
    var isBluetooth = false
    var outputKind: OutputKind = .none

    /// System volume below maximum where that changes the samples (`AudioSessionManager.volumeBelowMax`).
    var volumeBelowMax = false

    /// The sleep timer is fading the music out (its last 10 seconds).
    var fading = false
    /// `fading` is the soft rise after Pure Sound was switched, not the sleep timer.
    var levelRising = false

    /// iOS Spatial Audio is on for this app (AirPods and Beats). It processes the sound after the app.
    var spatialAudio = false

    /// Every sample leaves the app exactly as decoded.
    var samplesUntouched: Bool {
        !isDSDConversion && !resampledByApp && !resampledBySystem && !eqActive && !loudnessActive
            && !gainApplied && downmixedFromChannels == 0 && decodedCodec.isEmpty
            && !volumeBelowMax && !fading && outputRate > 0
    }

    /// A USB Bluetooth transmitter: it receives PCM like a DAC, then re-encodes it with a lossy codec.
    var isTransmitter: Bool { outputKind == .bluetoothTransmitter }

    /// Nothing between the decoder and the DAC changes the samples.
    var isBitPerfect: Bool { samplesUntouched && !isBluetooth && !isTransmitter }

    /// Untouched up to a USB Bluetooth transmitter, which then re-encodes with its lossy codec.
    var isBitPerfectToTransmitter: Bool { samplesUntouched && isTransmitter }
}

enum DrainReason {
    case endOfQueue
    case reconfigure(UpcomingTrack)
}

/// Snapshot polled by the UI.
struct EngineSnapshot {
    let token: UUID
    let entryID: UUID
    let seconds: Double
    let duration: Double
    let status: OutputStatus
}

/// Gapless, sample-rate-matching player built on AVAudioEngine.
///
/// Decoded buffers are scheduled back to back on one AVAudioPlayerNode, so consecutive tracks with the same
/// format play with no gap. When the next track needs a different hardware rate (or DoP on/off),
/// the engine lets the current track finish, then rebuilds the graph at the new rate.
final class PlaybackEngine {
    // Callbacks, always delivered on the main queue.
    var onDrained: ((DrainReason) -> Void)?
    var onError: ((Error) -> Void)?
    var onConfigurationChange: (() -> Void)?

    private final class Segment {
        let token: UUID
        let entryID: UUID
        let source: PCMSource
        let gain: Float
        let length: AVAudioFramePosition
        var status: OutputStatus
        var startFrame: AVAudioFramePosition
        var offset: AVAudioFramePosition
        var eof = false

        init(track: UpcomingTrack, source: PCMSource, startFrame: AVAudioFramePosition, status: OutputStatus) {
            token = track.token
            entryID = track.entryID
            self.source = source
            gain = track.gain
            length = source.length
            self.status = status
            self.startFrame = startFrame
            offset = 0
        }
    }

    private let queue = DispatchQueue(label: "player.audio", qos: .userInteractive)
    private let lock = NSLock()

    // Guarded by `lock` (read from the main thread too).
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var segments: [Segment] = []
    private var lastPlayedFrame: AVAudioFramePosition = 0
    private var graphRate: Double = 0
    /// Sleep-timer fade level (1 = untouched). Never applied to DoP.
    private var fadeVolume: Float = 1
    /// Tests: when set, the calls the audio queue ran, in its order ("pause", "processing", "start", "fade 1.00").
    private var callLog: [String]?

    // Only touched on `queue`.
    private var eq: AVAudioUnitEQ?
    private var loudnessEQ: AVAudioUnitEQ?
    private var graphFormat: AVAudioFormat?
    private var graphIsDoP = false
    private var generation = 0
    private var freeBuffers: [AVAudioPCMBuffer] = []
    private var decodingIndex: Int?
    private var framesScheduled: AVAudioFramePosition = 0
    private var upcoming: UpcomingTrack?
    private var consumed: Set<UUID> = []
    private var waitingForNext = false
    private var drainScheduled = false
    private var processing: ProcessingSettings
    private var matchSampleRate = true
    /// Rates the current output refused, so we do not break gapless playback trying again.
    private var refusedRates: [String: Set<Double>] = [:]
    /// Outputs where DoP could not be used (DAC refused the DoP rate).
    private var dopRefusedRoutes: Set<String> = []
    private var configObserver: NSObjectProtocol?
    /// Whether playback should be running (survives an engine stop caused by a configuration change).
    private var wantsPlaying = false
    private var graphHardwareRate: Double = 0
    private var graphRouteID = ""
    private var activeTrack: UpcomingTrack?
    private var needsSessionActivateOnResume = false
    private var startRequestID = 0
    private var retryWork: DispatchWorkItem?

    /// Bands in the EQ unit: the 10-band graphic EQ, or a headphone profile of up to 16 filters.
    static let eqBandCount = 16

    private static let bufferSeconds = 0.25
    /// 3 seconds decoded ahead: survives hiccups on slow outputs (AirPlay, iPhone Mirroring, Bluetooth).
    private static let bufferCount = 12
    private static let maxTransientStartRetries = 2

    static let transientStartErrorCodes: Set<Int> = [
        -66681,        // kAudioQueueErr_CannotStart
        -66665,        // kAudioQueueErr_CannotStartYet
        560_227_702,   // kAudioHardwareBadDeviceError ('!dev')
        560_947_818,   // kAudioHardwareBadObjectError ('!obj')
        1_852_797_029, // kAudioHardwareIllegalOperationError ('nope')
        561_015_905,   // AVAudioSessionErrorCodeCannotStartPlaying ('!pla')
        -10863,        // kAudioUnitErr_CannotDoInCurrentContext
    ]

    static func isTransientOutputStartError(_ error: Error) -> Bool {
        let ns = error as NSError
        if transientStartErrorCodes.contains(ns.code) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
           transientStartErrorCodes.contains(underlying.code) {
            return true
        }
        return false
    }

    var hasActiveGraph: Bool {
        lock.withLock { engine != nil && player != nil && !segments.isEmpty }
    }

    /// Computes the wall-clock render start time (in seconds since 1970) compensating for device hardware latency and user offset.
    /// Positive `userOffsetMs` delays playback ("Later (+)"); negative advances it ("Earlier (-)").
    static func scheduledRenderEpoch(baseLocalEpoch: Double, userOffsetMs: Int, hardwareLatencySec: Double) -> Double {
        baseLocalEpoch + Double(userOffsetMs) / 1000.0 - max(0, hardwareLatencySec)
    }

    init(processing: ProcessingSettings) {
        self.processing = processing
    }

    // MARK: - Public API (any thread; work happens on the audio queue)

    func start(
        _ track: UpcomingTrack,
        at seconds: Double,
        upcoming next: UpcomingTrack?,
        paused: Bool,
        matchSampleRate: Bool,
        keepEngineRunning: Bool = false,
        onReady: (@Sendable () -> Void)? = nil
    ) {
        queue.async { [self] in
            logCall("start")
            retryWork?.cancel()
            retryWork = nil
            startRequestID += 1
            let requestID = startRequestID
            self.matchSampleRate = matchSampleRate
            upcoming = next
            startWithRetry(
                requestID: requestID,
                track: track,
                seconds: seconds,
                upcoming: next,
                paused: paused,
                keepEngineRunning: keepEngineRunning,
                onReady: onReady,
                attempt: 0
            )
        }
    }

    private func startWithRetry(
        requestID: Int,
        track: UpcomingTrack,
        seconds: Double,
        upcoming next: UpcomingTrack?,
        paused: Bool,
        keepEngineRunning: Bool,
        onReady: (@Sendable () -> Void)?,
        attempt: Int
    ) {
        guard startRequestID == requestID else { return }
        upcoming = next
        do {
            try startOnQueue(track, at: seconds, paused: paused, keepEngineRunning: keepEngineRunning)
            if let onReady {
                DispatchQueue.main.async { onReady() }
            }
        } catch {
            teardown()
            if Self.isTransientOutputStartError(error), attempt < Self.maxTransientStartRetries {
                let delaySec = 0.35 * Double(attempt + 1)
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.startRequestID == requestID else { return }
                    self.retryWork = nil
                    self.startWithRetry(
                        requestID: requestID,
                        track: track,
                        seconds: seconds,
                        upcoming: next,
                        paused: paused,
                        keepEngineRunning: keepEngineRunning,
                        onReady: onReady,
                        attempt: attempt + 1
                    )
                }
                retryWork = work
                queue.asyncAfter(deadline: .now() + delaySec, execute: work)
            } else {
                report(error)
            }
        }
    }

    func playScheduled(
        atPosition seconds: Double,
        localEpoch acousticTargetLocalEpoch: Double,
        onStarted: (@Sendable (Double) -> Void)? = nil
    ) {
        queue.async { [self] in
            retryWork?.cancel()
            retryWork = nil
            startRequestID += 1
            let requestID = startRequestID
            playScheduledOnQueue(
                requestID: requestID,
                seconds: seconds,
                acousticTargetLocalEpoch: acousticTargetLocalEpoch,
                onStarted: onStarted,
                attempt: 0
            )
        }
    }

    private func playScheduledOnQueue(
        requestID: Int,
        seconds: Double,
        acousticTargetLocalEpoch: Double,
        onStarted: (@Sendable (Double) -> Void)?,
        attempt: Int
    ) {
        guard startRequestID == requestID, currentSegment() != nil else { return }
        let trackToRebuild = activeTrack
        let savedUpcoming = upcoming
        let engine: AVAudioEngine
        let player: AVAudioPlayerNode
        let seg: Segment
        do {
            let ready = try ensureReadyForLiveStart(at: seconds, keepEngineRunning: true)
            engine = ready.0
            player = ready.1
            seg = ready.2
            wantsPlaying = true
            if !engine.isRunning {
                try engine.start()
            }
        } catch {
            teardown()
            if Self.isTransientOutputStartError(error),
               attempt < Self.maxTransientStartRetries,
               let trackToRebuild {
                upcoming = savedUpcoming
                let delaySec = 0.35 * Double(attempt + 1)
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.startRequestID == requestID else { return }
                    self.retryWork = nil
                    self.upcoming = savedUpcoming
                    self.retryPlayScheduledAfterTransientError(
                        requestID: requestID,
                        track: trackToRebuild,
                        seconds: seconds,
                        acousticTargetLocalEpoch: acousticTargetLocalEpoch,
                        onStarted: onStarted,
                        nextAttempt: attempt + 1
                    )
                }
                retryWork = work
                queue.asyncAfter(deadline: .now() + delaySec, execute: work)
            } else {
                report(error)
            }
            return
        }

        let hwLatency = hardwareOutputLatencySeconds()
        let nowEpoch = Date().timeIntervalSince1970
        let renderEpoch = Self.scheduledRenderEpoch(baseLocalEpoch: acousticTargetLocalEpoch, userOffsetMs: 0, hardwareLatencySec: hwLatency)
        let delay = renderEpoch - nowEpoch

        let rate = seg.source.format.sampleRate
        let durationSec = seg.length > 0 ? Double(seg.length) / rate : 0
        let playPos: Double
        let scheduleDelay: Double
        if delay >= 0.008 {
            playPos = durationSec > 0 ? min(max(0, seconds), durationSec) : max(0, seconds)
            scheduleDelay = delay
        } else {
            let catchupLead = 0.06
            let late = max(0, -delay) + catchupLead
            let rawPos = max(0, seconds) + late
            playPos = durationSec > 0 ? min(durationSec, rawPos) : rawPos
            scheduleDelay = catchupLead
        }

        let segOffsetSec = lock.withLock { Double(seg.offset) / rate }
        let lastPlayed = lock.withLock { lastPlayedFrame }
        let alreadyPreFilled = !player.isPlaying && lastPlayed == 0 && abs(segOffsetSec - playPos) <= 0.015

        if !alreadyPreFilled {
            resetSegmentAndFill(seg, player: player, to: playPos)
        }

        let elapsedDuringSeek = Date().timeIntervalSince1970 - nowEpoch
        let remainingDelay = max(0.005, scheduleDelay - max(0, elapsedDuringSeek))
        let finalHostSec = AVAudioTime.seconds(forHostTime: mach_absolute_time()) + remainingDelay
        let targetTime = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: finalHostSec))
        wantsPlaying = true
        player.play(at: targetTime)

        if let onStarted {
            DispatchQueue.main.async { onStarted(playPos) }
        }
    }

    private func retryPlayScheduledAfterTransientError(
        requestID: Int,
        track: UpcomingTrack,
        seconds: Double,
        acousticTargetLocalEpoch: Double,
        onStarted: (@Sendable (Double) -> Void)?,
        nextAttempt: Int
    ) {
        guard startRequestID == requestID else { return }
        let savedUpcoming = upcoming
        do {
            let hwLatency = hardwareOutputLatencySeconds()
            let nowEpoch = Date().timeIntervalSince1970
            let delay = Self.scheduledRenderEpoch(baseLocalEpoch: acousticTargetLocalEpoch, userOffsetMs: 0, hardwareLatencySec: hwLatency) - nowEpoch
            let catchupPos = delay < 0.008 ? max(0, seconds) + max(0, -delay) + 0.06 : max(0, seconds)
            try startOnQueue(track, at: catchupPos, paused: true, keepEngineRunning: true)
            upcoming = savedUpcoming
        } catch {
            teardown()
            if Self.isTransientOutputStartError(error), nextAttempt < Self.maxTransientStartRetries {
                let delaySec = 0.35 * Double(nextAttempt + 1)
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.startRequestID == requestID else { return }
                    self.retryWork = nil
                    self.upcoming = savedUpcoming
                    self.retryPlayScheduledAfterTransientError(
                        requestID: requestID,
                        track: track,
                        seconds: seconds,
                        acousticTargetLocalEpoch: acousticTargetLocalEpoch,
                        onStarted: onStarted,
                        nextAttempt: nextAttempt + 1
                    )
                }
                retryWork = work
                queue.asyncAfter(deadline: .now() + delaySec, execute: work)
            } else {
                report(error)
            }
            return
        }
        playScheduledOnQueue(
            requestID: requestID,
            seconds: seconds,
            acousticTargetLocalEpoch: acousticTargetLocalEpoch,
            onStarted: onStarted,
            attempt: nextAttempt
        )
    }

    func nudgePlayback(bySongSeconds deltaSec: Double) {
        queue.async { [self] in
            guard abs(deltaSec) >= 0.001, let engine, let player, player.isPlaying, let seg = currentSegment() else { return }
            do {
                if !engine.isRunning { try engine.start() }
            } catch {
                if Self.isTransientOutputStartError(error) {
                    DispatchQueue.main.async { self.onConfigurationChange?() }
                } else {
                    report(error)
                }
                return
            }

            var played = lock.withLock { lastPlayedFrame }
            if let nodeTime = player.lastRenderTime, nodeTime.isSampleTimeValid,
               let playerTime = player.playerTime(forNodeTime: nodeTime) {
                played = max(0, playerTime.sampleTime)
            }
            let (segStartFrame, segOffset) = lock.withLock { (seg.startFrame, seg.offset) }
            let rate = seg.source.format.sampleRate
            let currentSec = Double(max(0, played - segStartFrame) + segOffset) / rate
            let leadSec = 0.06
            let durationSec = seg.length > 0 ? Double(seg.length) / rate : 0
            var targetPos = max(0, currentSec + leadSec + deltaSec)
            if durationSec > 0 {
                targetPos = min(max(0, durationSec - 0.1), targetPos)
            }

            resetSegmentAndFill(seg, player: player, to: targetPos)

            let finalHostSec = AVAudioTime.seconds(forHostTime: mach_absolute_time()) + leadSec
            let targetTime = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: finalHostSec))
            wantsPlaying = true
            player.play(at: targetTime)
        }
    }

    private func resetSegmentAndFill(_ seg: Segment, player: AVAudioPlayerNode, to seconds: Double) {
        generation += 1
        player.stop()
        let frame = AVAudioFramePosition(max(0, seconds) * seg.source.format.sampleRate)
        do {
            try seg.source.seek(to: frame)
        } catch {
            report(error)
        }
        seg.startFrame = 0
        seg.offset = frame
        seg.eof = false
        lock.withLock {
            segments = [seg]
            lastPlayedFrame = 0
        }
        consumed = [seg.token]
        decodingIndex = 0
        framesScheduled = 0
        drainScheduled = false
        waitingForNext = false
        makeBufferPool()
        fill()
    }

    func setUpcoming(_ next: UpcomingTrack?) {
        queue.async { [self] in
            upcoming = next
            if waitingForNext {
                waitingForNext = false
                if advanceToNext() { fill() }
            }
        }
    }

    func pause() {
        queue.async { [self] in
            logCall("pause")
            retryWork?.cancel()
            retryWork = nil
            startRequestID += 1
            wantsPlaying = false
            player?.pause()
            engine?.pause()
            AudioSessionManager.releaseExclusiveAccessIfNeeded()
        }
    }

    func resume() {
        queue.async { [self] in
            retryWork?.cancel()
            retryWork = nil
            startRequestID += 1
            let requestID = startRequestID
            guard let initialPlayer = lock.withLock({ self.player }),
                  let initialSeg = currentSegment() else { return }
            let resumeSec = currentSegmentSeconds(initialSeg, player: initialPlayer)
            let trackToRebuild = activeTrack
            let savedUpcoming = upcoming
            do {
                let (engine, player, _, _) = try ensureReadyForLiveStart(at: resumeSec, keepEngineRunning: true)
                wantsPlaying = true
                if !engine.isRunning { try engine.start() }
                player.play()
            } catch {
                teardown()
                if Self.isTransientOutputStartError(error), let trackToRebuild {
                    upcoming = savedUpcoming
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.startRequestID == requestID else { return }
                        self.retryWork = nil
                        self.startWithRetry(
                            requestID: requestID,
                            track: trackToRebuild,
                            seconds: resumeSec,
                            upcoming: savedUpcoming,
                            paused: false,
                            keepEngineRunning: false,
                            onReady: nil,
                            attempt: 1
                        )
                    }
                    retryWork = work
                    queue.asyncAfter(deadline: .now() + 0.35, execute: work)
                } else {
                    report(error)
                }
            }
        }
    }

    func stop() {
        queue.async { [self] in
            retryWork?.cancel()
            retryWork = nil
            startRequestID += 1
            activeTrack = nil
            teardown()
        }
    }

    func seek(to seconds: Double, resumePlaying: Bool) {
        queue.async { [self] in
            retryWork?.cancel()
            retryWork = nil
            startRequestID += 1
            let requestID = startRequestID
            guard let initialPlayer = lock.withLock({ self.player }),
                  let initialSeg = currentSegment() else { return }
            if !resumePlaying {
                resetSegmentAndFill(initialSeg, player: initialPlayer, to: seconds)
                wantsPlaying = false
                return
            }
            let trackToRebuild = activeTrack
            let savedUpcoming = upcoming
            do {
                let (engine, player, seg, didRebuild) = try ensureReadyForLiveStart(at: seconds, keepEngineRunning: true)
                if !didRebuild {
                    resetSegmentAndFill(seg, player: player, to: seconds)
                }
                wantsPlaying = true
                if !engine.isRunning { try engine.start() }
                player.play()
            } catch {
                teardown()
                if Self.isTransientOutputStartError(error), let trackToRebuild {
                    upcoming = savedUpcoming
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.startRequestID == requestID else { return }
                        self.retryWork = nil
                        self.startWithRetry(
                            requestID: requestID,
                            track: trackToRebuild,
                            seconds: seconds,
                            upcoming: savedUpcoming,
                            paused: false,
                            keepEngineRunning: false,
                            onReady: nil,
                            attempt: 1
                        )
                    }
                    retryWork = work
                    queue.asyncAfter(deadline: .now() + 0.35, execute: work)
                } else {
                    report(error)
                }
            }
        }
    }

    func updateProcessing(_ settings: ProcessingSettings) {
        queue.async { [self] in
            // Route changes resend the same settings: don't touch the EQ unit for nothing.
            guard settings != processing else { return }
            logCall("processing")
            processing = settings
            applyEQ()
            applyLoudnessEQ()
            // EQ / loudness changes apply live, so the bit-perfect status of what is playing must follow at once.
            lock.withLock {
                for seg in segments {
                    seg.status.eqActive = settings.eqIsActive && !seg.status.isDoP
                    seg.status.eqName = settings.eqName
                    seg.status.loudnessActive = settings.loudnessContour.isActive && !seg.status.isDoP
                    seg.status.loudnessPhon = settings.loudnessContour.phon
                }
            }
        }
    }

    func setMatchSampleRate(_ on: Bool) {
        queue.async { [self] in matchSampleRate = on }
    }

    /// Sleep-timer fade: scales the whole output (1 = untouched). A DoP stream is never scaled,
    /// because that would turn it into noise.
    func setFadeVolume(_ volume: Float) {
        queue.async { [self] in
            logCall(String(format: "fade %.2f", volume))
            lock.withLock { fadeVolume = volume }
            if !graphIsDoP { engine?.mainMixerNode.outputVolume = volume }
        }
    }

    /// Tests: start (or stop and clear) the log of the calls the audio queue runs.
    func setCallLogging(_ on: Bool) { queue.sync { callLog = on ? [] : nil } }

    /// Tests: the calls run so far, after everything already sent to the audio queue.
    func loggedCalls() -> [String] { queue.sync { callLog ?? [] } }

    /// Tests: the level the sleep timer and Pure Sound rise left (1 = untouched).
    var currentFadeVolume: Float { queue.sync { lock.withLock { fadeVolume } } }

    private func logCall(_ name: String) {
        if callLog != nil { callLog?.append(name) }
    }

    /// Current position, polled by the UI a few times per second.
    func snapshot() -> EngineSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard let player, !segments.isEmpty, graphRate > 0 else { return nil }
        var played = lastPlayedFrame
        if let nodeTime = player.lastRenderTime, nodeTime.isSampleTimeValid,
           let playerTime = player.playerTime(forNodeTime: nodeTime) {
            played = max(0, playerTime.sampleTime)
            lastPlayedFrame = played
        }
        guard let seg = segments.last(where: { $0.startFrame <= played }) ?? segments.first else { return nil }
        let rate = seg.source.format.sampleRate
        let pos = Double(max(0, played - seg.startFrame) + seg.offset) / rate
        let duration = seg.length > 0 ? Double(seg.length) / rate : 0
        var status = seg.status
        status.fading = fadeVolume < 1 && !status.isDoP
        return EngineSnapshot(token: seg.token, entryID: seg.entryID,
                              seconds: duration > 0 ? min(pos, duration) : pos,
                              duration: duration, status: status)
    }

    // MARK: - Audio queue internals

    private func currentSegmentSeconds(_ seg: Segment, player: AVAudioPlayerNode) -> Double {
        var played = lock.withLock { lastPlayedFrame }
        if let nodeTime = player.lastRenderTime, nodeTime.isSampleTimeValid,
           let playerTime = player.playerTime(forNodeTime: nodeTime) {
            played = max(0, playerTime.sampleTime)
        }
        let (segStartFrame, segOffset) = lock.withLock { (seg.startFrame, seg.offset) }
        let rate = max(1.0, seg.source.format.sampleRate)
        return Double(max(0, played - segStartFrame) + segOffset) / rate
    }

    private func ensureReadyForLiveStart(
        at seconds: Double,
        keepEngineRunning: Bool
    ) throws -> (AVAudioEngine, AVAudioPlayerNode, Segment, Bool) {
        let (existingEngine, existingPlayer, existingSeg) = lock.withLock {
            (self.engine, self.player, segments.first)
        }
        guard let engine = existingEngine, let player = existingPlayer, let seg = existingSeg else {
            throw NSError(domain: "com.apple.coreaudio.avfaudio", code: -66681)
        }
        if needsSessionActivateOnResume {
            let currentRoute = AudioSessionManager.routeID
            let needsRateNegotiation = matchSampleRate
                && (activeTrack?.desiredRate ?? 0) > 0
                && abs((activeTrack?.desiredRate ?? 0) - graphHardwareRate) > 0.5
                && AudioSessionManager.canUseHighRates
            if let track = activeTrack,
               (track.wantsDoP || currentRoute != graphRouteID || needsRateNegotiation) {
                let savedUpcoming = upcoming
                try startOnQueue(track, at: seconds, paused: true, keepEngineRunning: keepEngineRunning)
                upcoming = savedUpcoming
                let (rebuiltEngine, rebuiltPlayer, rebuiltSeg) = lock.withLock {
                    (self.engine, self.player, segments.first)
                }
                guard let rebuiltEngine, let rebuiltPlayer, let rebuiltSeg else {
                    throw NSError(domain: "com.apple.coreaudio.avfaudio", code: -66681)
                }
                return (rebuiltEngine, rebuiltPlayer, rebuiltSeg, true)
            }
            let pcmRate = (activeTrack?.wantsDoP == true) ? (activeTrack?.fallbackRate ?? 0) : (activeTrack?.desiredRate ?? 0)
            activatePCM(rate: matchSampleRate ? pcmRate : 0, route: currentRoute)
            needsSessionActivateOnResume = false
        }
        return (engine, player, seg, false)
    }

    private func startOnQueue(_ track: UpcomingTrack, at seconds: Double, paused: Bool, keepEngineRunning: Bool) throws {
        teardown()
        activeTrack = track

        let route = AudioSessionManager.routeID
        let shouldActivateAndStart = !paused || keepEngineRunning
        // Remembered per output AND per DoP rate: a DAC that refuses DSD256 may still take DSD64/128.
        let dopKey = "\(route)@\(track.desiredRate)"
        // Never DoP to a Bluetooth transmitter (canTryDoP is false for one).
        let tryDoP = shouldActivateAndStart && track.wantsDoP && AudioSessionManager.canTryDoP && !dopRefusedRoutes.contains(dopKey)
        var allowDoP = false
        if shouldActivateAndStart {
            if tryDoP {
                // DoP always needs the exact DoP rate.
                let actual = AudioSessionManager.activate(preferredRate: track.desiredRate)
                allowDoP = abs(actual - track.desiredRate) < 0.5
                // The DAC (or iOS) cannot run at the DoP rate: convert DSD to PCM instead, and remember it.
                // The output can't run at that rate for PCM either.
                if !allowDoP {
                    dopRefusedRoutes.insert(dopKey)
                    refusedRates[route, default: []].insert(track.desiredRate)
                }
            }
            if !allowDoP {
                // PCM only switches rate when "match sample rate" is on.
                let pcmRate = track.wantsDoP ? track.fallbackRate : track.desiredRate
                activatePCM(rate: matchSampleRate ? pcmRate : 0, route: route)
            }
        }

        // A fresh engine picks up the new hardware format reliably.
        let engine = AVAudioEngine()
        let hwFormat = engine.outputNode.outputFormat(forBus: 0)
        #if targetEnvironment(macCatalyst)
        let fallbackRate = MacAudioHAL.currentOutput().sampleRate > 0 ? MacAudioHAL.currentOutput().sampleRate : 48_000
        #else
        let fallbackRate = AVAudioSession.sharedInstance().sampleRate > 0 ? AVAudioSession.sharedInstance().sampleRate : 48_000
        #endif
        let hwRate = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : fallbackRate
        let hwChannels: AVAudioChannelCount = hwFormat.channelCount > 0 ? hwFormat.channelCount : 2
        let source = try track.makeSource(hwRate, hwChannels, allowDoP)
        let format = source.format

        let nodes = Self.connectNodes(in: engine, format: format, outputFormat: hwFormat)
        let player = nodes.player
        // 1 (untouched) unless the sleep timer is fading out; DoP is never scaled.
        engine.mainMixerNode.outputVolume = source.isDoP ? 1 : lock.withLock { fadeVolume }
        engine.prepare()

        self.eq = nodes.eq
        self.loudnessEQ = nodes.loudnessEQ
        graphFormat = format
        graphIsDoP = source.isDoP
        applyEQ()
        applyLoudnessEQ()

        let seg = Segment(track: track, source: source, startFrame: 0,
                          status: makeStatus(track: track, source: source, hwRate: hwRate))
        if seconds > 0 {
            let frame = AVAudioFramePosition(seconds * format.sampleRate)
            try source.seek(to: frame)
            seg.offset = frame
        }

        lock.withLock {
            self.engine = engine
            self.player = player
            segments = [seg]
            lastPlayedFrame = 0
            graphRate = format.sampleRate
        }
        consumed = [track.token]
        decodingIndex = 0
        framesScheduled = 0
        drainScheduled = false
        waitingForNext = false

        graphHardwareRate = hwRate
        graphRouteID = route
        needsSessionActivateOnResume = !shouldActivateAndStart
        wantsPlaying = !paused
        observeConfigurationChanges(of: engine)
        makeBufferPool()
        if shouldActivateAndStart {
            try engine.start()
            fill()
            if !paused {
                player.play()
            }
        } else {
            // Prepare and pre-fill buffers without starting HAL I/O or mutating an active iPad Standby session.
            fill()
        }
    }

    /// The path every song takes: player, EQ, loudness EQ, mixer, output. The bit-perfect test renders through
    /// this same function, so it checks the path the app really uses.
    static func connectNodes(in engine: AVAudioEngine, format: AVAudioFormat, outputFormat: AVAudioFormat)
        -> (player: AVAudioPlayerNode, eq: AVAudioUnitEQ, loudnessEQ: AVAudioUnitEQ) {
        let player = AVAudioPlayerNode()
        let eq = AVAudioUnitEQ(numberOfBands: PlaybackEngine.eqBandCount)
        let loudnessEQ = AVAudioUnitEQ(numberOfBands: ISO226Loudness.bandCount)
        engine.attach(player)
        engine.attach(eq)
        engine.attach(loudnessEQ)
        engine.connect(player, to: eq, format: format)
        engine.connect(eq, to: loudnessEQ, format: format)
        engine.connect(loudnessEQ, to: engine.mainMixerNode, format: format)
        if outputFormat.sampleRate > 0 && outputFormat.channelCount > 0 {
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: outputFormat)
        }
        player.volume = 1
        return (player, eq, loudnessEQ)
    }

    /// How long rendered audio takes to be heard (large for Bluetooth: AirPods about 0.15 to 0.3 s).
    /// `snapshot()` is the rendered position and does not include it.
    func outputLatency() -> Double {
        let current = lock.withLock { engine }
        let nodeLat = max(0, current?.outputNode.presentationLatency ?? 0)
        #if targetEnvironment(macCatalyst)
        return max(nodeLat, MacAudioHAL.outputLatencySeconds())
        #else
        return max(nodeLat, AVAudioSession.sharedInstance().outputLatency)
        #endif
    }

    private func hardwareOutputLatencySeconds() -> Double {
        let nodeLat = max(0, engine?.outputNode.presentationLatency ?? 0)
        #if targetEnvironment(macCatalyst)
        return max(nodeLat, MacAudioHAL.outputLatencySeconds())
        #else
        return max(nodeLat, AVAudioSession.sharedInstance().outputLatency)
        #endif
    }

    /// Asks the output for `rate`. If a USB output refuses it, tries half that rate in the same family
    /// (192 → 96 → 48 kHz, 176.4 → 88.2 → 44.1 kHz), so the app's converter does a clean 2:1 step instead of
    /// converting to whatever rate iOS lands on. Refused rates are remembered per output and never asked again
    /// (asking makes iOS reconfigure the output, which would break gapless playback).
    @discardableResult
    private func activatePCM(rate: Double, route: String) -> Double {
        guard rate > 0 else { return AudioSessionManager.activate(preferredRate: 0) }
        let kind = AudioSessionManager.outputKind
        let highRateCapable = AudioSessionManager.canUseHighRates
        // Never attempt > 48 kHz ladders on 48 kHz-capped USB-C EarPods / 3.5 mm adapters / Bluetooth (avoids session drop glitches).
        if !highRateCapable && kind != .bluetoothTransmitter {
            if rate <= 48_000 {
                return AudioSessionManager.activate(preferredRate: rate)
            }
            return AudioSessionManager.activate(preferredRate: 48_000)
        }
        let ladder = (AudioSessionManager.isUSBOutput || highRateCapable) ? PlaybackEngine.fallbackRates(from: rate) : [rate]
        for candidate in ladder where refusedRates[route]?.contains(candidate) != true {
            let actual = AudioSessionManager.activate(preferredRate: candidate)
            if abs(actual - candidate) < 0.5 { return actual }
            refusedRates[route, default: []].insert(candidate)
        }
        // Every candidate was refused (now or before): keep the rate the output runs at; the app converts to it.
        return AudioSessionManager.activate(preferredRate: 0)
    }

    /// `rate`, then its halves down to 44.1 / 48 kHz. A rate under 44.1 kHz is only tried as it is.
    static func fallbackRates(from rate: Double) -> [Double] {
        var rates = [rate]
        var next = rate / 2
        while next >= 44_100 - 0.5 {
            rates.append(next)
            next /= 2
        }
        return rates
    }

    private func makeStatus(track: UpcomingTrack, source: PCMSource, hwRate: Double) -> OutputStatus {
        var s = OutputStatus()
        s.nativeRate = source.nativeRate
        s.outputRate = hwRate
        s.isDoP = source.isDoP
        s.isDSDConversion = source.isDSDConversion
        s.dsdUltrasonicFiltered = source.dsdUltrasonicFiltered
        s.dsdGainDB = source.isDSDConversion ? track.dsdGainDB : nil
        s.dsdGainIsAuto = source.isDSDConversion && track.dsdGainIsAuto
        s.downmixedFromChannels = source.downmixedFromChannels
        s.decodedCodec = source.decodedCodec ?? ""
        s.resampledByApp = source.isResampled
        s.upsampleRequested = track.fallbackRate > source.nativeRate + 0.5
        s.resampledBySystem = abs(source.format.sampleRate - hwRate) > 0.5
        s.eqActive = processing.eqIsActive && !source.isDoP
        s.eqName = processing.eqName
        s.loudnessActive = processing.loudnessContour.isActive && !source.isDoP
        s.loudnessPhon = processing.loudnessContour.phon
        s.gainApplied = track.gain != 1 && !source.isDoP
        s.replayGainApplied = track.replayGainApplied && !source.isDoP
        s.headroomDB = source.isDoP ? 0 : track.headroomDB
        s.headroomEstimated = !source.isDoP && track.headroomEstimated
        s.headroomEnabled = !source.isDoP && track.headroomEnabled
        s.routeName = AudioSessionManager.routeName
        s.isUSB = AudioSessionManager.isUSBOutput
        s.isBluetooth = AudioSessionManager.isBluetoothOutput
        s.outputKind = AudioSessionManager.outputKind
        return s
    }

    private func teardown() {
        generation += 1
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        let (e, p) = lock.withLock { () -> (AVAudioEngine?, AVAudioPlayerNode?) in
            let pair = (engine, player)
            engine = nil
            player = nil
            segments = []
            lastPlayedFrame = 0
            graphRate = 0
            return pair
        }
        p?.stop()
        e?.stop()
        AudioSessionManager.releaseExclusiveAccessIfNeeded()
        eq = nil
        loudnessEQ = nil
        graphFormat = nil
        freeBuffers = []
        decodingIndex = nil
        framesScheduled = 0
        consumed = []
        waitingForNext = false
        drainScheduled = false
        needsSessionActivateOnResume = false
    }

    private func observeConfigurationChanges(of engine: AVAudioEngine) {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
    }

    /// iOS stops the engine when the output reconfigures. If the output and its rate are unchanged,
    /// simply restart in place (no gap, no rebuild). Only rebuild when something really changed.
    private func handleConfigurationChange() {
        queue.async { [self] in
            guard let engine, let player else { return }
            let sameRoute = AudioSessionManager.routeID == graphRouteID
            let hwRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
            let sameRate = abs(hwRate - graphHardwareRate) < 0.5
            if sameRoute && sameRate {
                guard wantsPlaying else { return }
                do {
                    if !engine.isRunning { try engine.start() }
                    if !player.isPlaying { player.play() }
                    return
                } catch {
                    // fall through to a rebuild
                }
            }
            DispatchQueue.main.async { self.onConfigurationChange?() }
        }
    }

    private func makeBufferPool() {
        guard let format = graphFormat else { return }
        let frames = AVAudioFrameCount(max(4096, format.sampleRate * PlaybackEngine.bufferSeconds))
        freeBuffers = (0..<PlaybackEngine.bufferCount).compactMap { _ in
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
        }
    }

    private func currentSegment() -> Segment? {
        lock.withLock {
            segments.last(where: { $0.startFrame <= lastPlayedFrame }) ?? segments.first
        }
    }

    /// Decodes and schedules until every free buffer is in flight.
    private func fill() {
        guard let player else { return }
        pruneFinishedSegments()
        while !freeBuffers.isEmpty {
            guard let index = decodingIndex else { break }
            let seg = lock.withLock { segments[index] }
            let buffer = freeBuffers.removeLast()
            do {
                try seg.source.read(into: buffer)
            } catch {
                buffer.frameLength = 0
                // The next song opened but can't be decoded, and the current one is still playing (3 seconds are
                // buffered ahead). Drop it here and let the current song finish: starting it then reports the error
                // with the right song name.
                if index > 0, seg.startFrame == framesScheduled, let next = upcoming, next.token == seg.token {
                    freeBuffers.append(buffer)
                    lock.withLock { segments.removeSubrange(index...) }
                    decodingIndex = index - 1
                    scheduleDrain(.reconfigure(next), on: player)
                    break
                }
                report(error)
            }
            if buffer.frameLength == 0 {
                freeBuffers.append(buffer)
                seg.eof = true
                if advanceToNext() { continue }
                break
            }
            Self.applyGain(seg.gain, to: buffer, isDoP: seg.status.isDoP)
            schedule(buffer, on: player)
        }
    }

    private func schedule(_ buffer: AVAudioPCMBuffer, on player: AVAudioPlayerNode) {
        framesScheduled += AVAudioFramePosition(buffer.frameLength)
        let gen = generation
        player.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard gen == self.generation else { return }
                self.freeBuffers.append(buffer)
                self.fill()
            }
        }
    }

    /// Called when the decoding segment reached its end. Returns true if decoding continues gaplessly.
    private func advanceToNext() -> Bool {
        guard let format = graphFormat, let player else { return false }
        guard let next = upcoming else {
            scheduleDrain(.endOfQueue, on: player)
            return false
        }
        if consumed.contains(next.token) {
            // The controller has not told us what follows yet.
            waitingForNext = true
            return false
        }
        let route = AudioSessionManager.routeID
        let refused = refusedRates[route] ?? []
        let nextUsesDoP = next.wantsDoP && AudioSessionManager.canTryDoP
            && !dopRefusedRoutes.contains("\(route)@\(next.desiredRate)")
        // The rate the next track would get: its DoP rate, or the first rate on the fallback ladder this output
        // hasn't refused (the same choice startOnQueue makes). 0 = keep the current rate and convert to it.
        var nextRate = 0.0
        if nextUsesDoP {
            nextRate = next.desiredRate
        } else if matchSampleRate {
            let pcmRate = next.wantsDoP ? next.fallbackRate : next.desiredRate
            if pcmRate > 0 {
                let kind = AudioSessionManager.outputKind
                // Same test as activatePCM, so a Mac output that runs above 48 kHz keeps gapless playback.
                let highRateCapable = AudioSessionManager.canUseHighRates
                if !highRateCapable && kind != .bluetoothTransmitter {
                    nextRate = pcmRate <= 48_000 ? pcmRate : 48_000
                } else {
                    let ladder = (AudioSessionManager.isUSBOutput || highRateCapable) ? PlaybackEngine.fallbackRates(from: pcmRate) : [pcmRate]
                    nextRate = ladder.first { !refused.contains($0) } ?? 0
                }
            }
        }
        let rateChange = nextRate > 0 && abs(nextRate - format.sampleRate) > 0.5
        let dopChange = nextUsesDoP != graphIsDoP
        if rateChange || dopChange {
            consumed.insert(next.token)
            scheduleDrain(.reconfigure(next), on: player)
            return false
        }
        do {
            let source = try next.makeSource(format.sampleRate, format.channelCount, graphIsDoP)
            guard source.format.channelCount == format.channelCount,
                  abs(source.format.sampleRate - format.sampleRate) < 0.5,
                  source.isDoP == graphIsDoP else {
                consumed.insert(next.token)
                scheduleDrain(.reconfigure(next), on: player)
                return false
            }
            let seg = Segment(track: next, source: source, startFrame: framesScheduled,
                              status: makeStatus(track: next, source: source, hwRate: lock.withLock { graphRate }))
            consumed.insert(next.token)
            let index = lock.withLock { () -> Int in
                segments.append(seg)
                return segments.count - 1
            }
            decodingIndex = index
            return true
        } catch {
            // Unplayable file. Not reported yet: the current song still has up to 3 seconds to play. When it has
            // finished, starting this one fails again and reports the error with the right song name.
            consumed.insert(next.token)
            scheduleDrain(.reconfigure(next), on: player)
            return false
        }
    }

    /// Schedules a one-frame silent buffer; when it has been heard, the queue has drained.
    private func scheduleDrain(_ reason: DrainReason, on player: AVAudioPlayerNode) {
        guard !drainScheduled, let format = graphFormat,
              let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2) else { return }
        drainScheduled = true
        silence.frameLength = graphIsDoP ? 2 : 1
        if let data = silence.floatChannelData {
            for c in 0..<Int(format.channelCount) {
                if graphIsDoP {
                    // Guarded by >= 176400 Hz DoP rate verification in startOnQueue (never active on <= 48 kHz routes).
                    // DoP idle pattern (markers 0x05 / 0xFA around DSD silence 0x69), not plain zeros,
                    // so the DAC stays locked in DSD mode instead of clicking out of it.
                    data[c][0] = Float(0x05_6969) / 8_388_608
                    data[c][1] = Float(0xFA_6969 - 0x100_0000) / 8_388_608
                } else {
                    data[c][0] = 0
                }
            }
        }
        let gen = generation
        player.scheduleBuffer(silence, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard gen == self.generation else { return }
                DispatchQueue.main.async { self.onDrained?(reason) }
            }
        }
    }

    /// Drops segments that have been fully heard so their files are closed.
    private func pruneFinishedSegments() {
        lock.withLock {
            guard segments.count > 1, let decodingIndex else { return }
            var drop = 0
            while drop + 1 < segments.count && drop + 1 <= decodingIndex
                    && segments[drop + 1].startFrame <= lastPlayedFrame {
                drop += 1
            }
            if drop > 0 {
                segments.removeFirst(drop)
                self.decodingIndex = decodingIndex - drop
            }
        }
    }

    static func applyGain(_ gain: Float, to buffer: AVAudioPCMBuffer, isDoP: Bool) {
        guard gain != 1, !isDoP, let data = buffer.floatChannelData else { return }
        var g = gain
        let n = vDSP_Length(buffer.frameLength)
        for c in 0..<Int(buffer.format.channelCount) {
            vDSP_vsmul(data[c], 1, &g, data[c], 1, n)
        }
    }

    /// Loads the EQ for the output in use (graphic bands or a headphone profile). Off, flat or DoP: bypassed.
    private func applyEQ() {
        guard let eq else { return }
        Self.applyEQ(processing, to: eq, isDoP: graphIsDoP, rate: graphFormat?.sampleRate ?? 0)
    }

    static func applyEQ(_ processing: ProcessingSettings, to eq: AVAudioUnitEQ, isDoP: Bool, rate: Double) {
        let active = processing.eqIsActive && !isDoP
        eq.setFilters(active ? processing.eqFilters : [], preampDB: active ? processing.eqPreampDB : 0,
                      mapping: processing.eqBandwidthMapping, sampleRate: rate > 0 ? rate : 48_000)
        eq.bypass = !active
    }

    /// Loads ISO 226:2023 volume-adaptive loudness filters. Bypassed cleanly when off, DoP, or USB DAC/transmitter.
    private func applyLoudnessEQ() {
        guard let loudnessEQ else { return }
        Self.applyLoudnessEQ(processing, to: loudnessEQ, isDoP: graphIsDoP, rate: graphFormat?.sampleRate ?? 0)
    }

    static func applyLoudnessEQ(_ processing: ProcessingSettings, to loudnessEQ: AVAudioUnitEQ, isDoP: Bool, rate: Double) {
        let contour = processing.loudnessContour
        let active = contour.isActive && !isDoP
        loudnessEQ.setFilters(active ? contour.filters : [], preampDB: active ? contour.preampDB : 0,
                              mapping: .warped, sampleRate: rate > 0 ? rate : 48_000)
        loudnessEQ.bypass = !active
    }

    private func report(_ error: Error) {
        DispatchQueue.main.async { self.onError?(error) }
    }
}
