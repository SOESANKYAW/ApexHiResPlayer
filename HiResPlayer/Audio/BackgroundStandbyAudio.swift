import AVFoundation
import Foundation
import UIKit

/// Active background keep-alive mode for `BackgroundStandbyAudio`.
enum StandbyAudioMode: Equatable {
    case off, mixableStandby, remoteCastingStandby
}

/// Manages ultra-low-CPU silent `AVAudioEngine` keep-alive for Hi-Res Connect on iOS/iPadOS:
/// - iPad: `.mixableStandby` (`.playback` + `[.mixWithOthers]`) when opt-in Background Standby is on OR while
///   receiving a Hi-Res Direct / Multi-Room session (keeps iPad alive across track boundaries even when locked).
/// - iPhone: `.remoteCastingStandby` (`.playback` + `[.mixWithOthers]`, without `.longFormAudio`) ONLY while
///   actively casting via Hi-Res Connect (AirPods-safe keep-alive: keeps iPhone 100% awake on Home Screen, Lock
///   Screen, and across app switches while reporting idle audio score so AirPods Pro do not hijack Mac/iPad).
///   With Lock Screen Controls While Sending on, the same keep-alive is not mixable, so the Lock Screen shows
///   the player (AirPods may then switch to the iPhone).
/// - Mac Catalyst: harmless no-op (`desiredMode` is always `.off`).
@MainActor
final class BackgroundStandbyAudio {
    static let shared = BackgroundStandbyAudio()

    private(set) var activeMode: StandbyAudioMode = .off
    private(set) var isStandbyActive = false

    #if !targetEnvironment(macCatalyst)
    private var isIPadUserStandbyEnabled = false
    private var isRemoteCastingActive = false
    private var isRemoteReceivingSessionActive = false
    private var isActivePlaybackRunning = false
    private var isInterrupted = false
    /// iPhone setting: Lock Screen Controls While Sending (non-mixable keep-alive while casting).
    private var isLockScreenWhileSendingEnabled = false
    /// Another app's audio interrupted the non-mixable keep-alive: the mixable one runs until that interruption
    /// ends, sending stops or the setting is changed.
    private var yieldedToOtherAudio = false
    private var yieldRestartPending = false
    private var configuredSessionMode: StandbyAudioMode = .off
    private var configuredShowsLockScreen = false
    private var engineSampleRate: Double = 0
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var interruptionObserver: NSObjectProtocol?
    private var resetObserver: NSObjectProtocol?
    private var configObserver: NSObjectProtocol?
    private var restartWork: DispatchWorkItem?
    #endif

    private static var isMacDevice: Bool {
        #if targetEnvironment(macCatalyst)
        return true
        #else
        return false
        #endif
    }

    private static var isIPadDevice: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        return UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }

    static var isSupportedDevice: Bool { isIPadDevice }

    nonisolated static func desiredMode(
        isMac: Bool,
        isIPad: Bool,
        isIPadUserStandbyEnabled: Bool,
        isRemoteCastingActive: Bool,
        isRemoteReceivingSessionActive: Bool,
        isActivePlaybackRunning: Bool,
        isInterrupted: Bool
    ) -> StandbyAudioMode {
        if isMac || isActivePlaybackRunning || isInterrupted {
            return .off
        }
        if isIPad {
            return (isIPadUserStandbyEnabled || isRemoteReceivingSessionActive) ? .mixableStandby : .off
        }
        return isRemoteCastingActive ? .remoteCastingStandby : .off
    }

    private init() {
        #if !targetEnvironment(macCatalyst)
        observeSessionNotifications()
        #endif
    }

    func setEnabled(_ enabled: Bool) {
        #if targetEnvironment(macCatalyst)
        _ = enabled
        activeMode = .off
        isStandbyActive = false
        #else
        guard Self.isIPadDevice else { return }
        isIPadUserStandbyEnabled = enabled
        if !enabled && !isRemoteReceivingSessionActive {
            isInterrupted = false
        }
        updateStandbyState()
        #endif
    }

    func setRemoteCastingActive(_ active: Bool) {
        #if targetEnvironment(macCatalyst)
        _ = active
        activeMode = .off
        isStandbyActive = false
        #else
        guard !Self.isIPadDevice else { return }
        let wasActive = isRemoteCastingActive
        isRemoteCastingActive = active
        if !active || !wasActive {
            isInterrupted = false
            yieldedToOtherAudio = false
            yieldRestartPending = false
        }
        updateStandbyState()
        #endif
    }

    /// Lock Screen Controls While Sending (iPhone only). A change while sending applies to the running keep-alive
    /// at once: the silent engine keeps going, so the stream to the Mac or iPad never stops.
    func setLockScreenControlsWhileSending(_ enabled: Bool) {
        #if targetEnvironment(macCatalyst)
        _ = enabled
        #else
        guard !Self.isIPadDevice else { return }
        isLockScreenWhileSendingEnabled = enabled
        yieldedToOtherAudio = false
        yieldRestartPending = false
        applyCastingSessionOptionsInPlace()
        #endif
    }

    func setRemoteReceivingSessionActive(_ active: Bool) {
        #if targetEnvironment(macCatalyst)
        _ = active
        activeMode = .off
        isStandbyActive = false
        #else
        guard Self.isIPadDevice else { return }
        let wasActive = isRemoteReceivingSessionActive
        isRemoteReceivingSessionActive = active
        if (!active && !isIPadUserStandbyEnabled) || (active && !wasActive) {
            isInterrupted = false
        }
        updateStandbyState()
        #endif
    }

    func setActivePlaybackRunning(_ running: Bool) {
        #if targetEnvironment(macCatalyst)
        _ = running
        activeMode = .off
        isStandbyActive = false
        #else
        isActivePlaybackRunning = running
        if running {
            isInterrupted = false
            stopStandbyForActivePlayback()
        } else {
            updateStandbyState()
        }
        #endif
    }

    /// Called when an `AVAudioSession` interruption begins while real playback or casting was active,
    /// so standby/keep-alive waits for `.ended` instead of reactivating mid-interruption.
    func handleInterruptionBegan() {
        #if !targetEnvironment(macCatalyst)
        if Self.isIPadDevice || !isRemoteCastingActive {
            isActivePlaybackRunning = false
        }
        beginInterruption()
        #endif
    }

    /// Ensures silent background keep-alive is running if required by current casting, receiving, or iPad standby state.
    func ensureStandbyActiveIfNeeded() {
        #if !targetEnvironment(macCatalyst)
        let mode = currentDesiredMode
        guard mode != .off else { return }
        if let engine, engine.isRunning, isStandbyActive, activeMode == mode {
            return
        }
        startStandbyEngine(for: mode)
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    /// Whether the casting keep-alive is the non-mixable one now.
    private var castingShowsLockScreen: Bool {
        isLockScreenWhileSendingEnabled && !yieldedToOtherAudio
    }

    /// Switches the running casting keep-alive between mixable and not, without stopping its engine.
    /// Not running: the next start picks the options up.
    private func applyCastingSessionOptionsInPlace() {
        guard activeMode == .remoteCastingStandby, isStandbyActive, let engine, engine.isRunning else { return }
        let showsLockScreen = castingShowsLockScreen
        guard showsLockScreen != configuredShowsLockScreen else { return }
        do {
            try AudioSessionManager.configureForRemoteCastingKeepAlive(showsLockScreen: showsLockScreen)
            configuredShowsLockScreen = showsLockScreen
        } catch {
            print("BackgroundStandbyAudio casting session options error: \(error)")
        }
        // An engine stopped by the category change restarts through its configuration-change observer.
    }

    /// An interruption began. Sending with the non-mixable keep-alive: another app (or a call) took the audio,
    /// and a music app never sends the end, so waiting would let iOS suspend the iPhone and stop the stream.
    /// The mixable keep-alive comes back instead (the other app keeps the Lock Screen); a call refuses it,
    /// and then the end of the call starts the keep-alive again as today.
    /// Called twice for one interruption (here and from PlayerController): the second call changes nothing.
    private func beginInterruption() {
        if !Self.isIPadDevice, isRemoteCastingActive, isLockScreenWhileSendingEnabled,
           !yieldedToOtherAudio || yieldRestartPending {
            yieldedToOtherAudio = true
            isInterrupted = false
            stopStandbyEngineOnly()
            yieldRestartPending = true
            scheduleStandbyRestart(delay: 0.3)
            return
        }
        isInterrupted = true
        stopStandbyEngineOnly()
    }

    private var currentDesiredMode: StandbyAudioMode {
        Self.desiredMode(
            isMac: Self.isMacDevice,
            isIPad: Self.isIPadDevice,
            isIPadUserStandbyEnabled: isIPadUserStandbyEnabled,
            isRemoteCastingActive: isRemoteCastingActive,
            isRemoteReceivingSessionActive: isRemoteReceivingSessionActive,
            isActivePlaybackRunning: isActivePlaybackRunning,
            isInterrupted: isInterrupted
        )
    }

    private func updateStandbyState() {
        let mode = currentDesiredMode
        if mode != .off {
            startStandbyEngine(for: mode)
        } else if isActivePlaybackRunning {
            stopStandbyForActivePlayback()
        } else {
            stopStandbyWhenOff()
        }
    }

    private func startStandbyEngine(for mode: StandbyAudioMode) {
        guard mode != .off else { return }
        restartWork?.cancel()
        restartWork = nil
        yieldRestartPending = false

        if let existing = engine, existing.isRunning, isStandbyActive, activeMode == mode {
            return
        }
        stopStandbyEngineOnly()

        do {
            switch mode {
            case .off:
                return
            case .mixableStandby:
                try AudioSessionManager.configureForBackgroundStandby()
            case .remoteCastingStandby:
                let showsLockScreen = castingShowsLockScreen
                try AudioSessionManager.configureForRemoteCastingKeepAlive(showsLockScreen: showsLockScreen)
                configuredShowsLockScreen = showsLockScreen
            }
            configuredSessionMode = mode
        } catch {
            print("BackgroundStandbyAudio session error (\(mode)): \(error)")
            activeMode = .off
            isStandbyActive = false
            return
        }

        // Match hardware sample rate to avoid resampling & iOS 18+ idle graph suspension.
        let sessionRate = AVAudioSession.sharedInstance().sampleRate
        let hwRate = (sessionRate.isFinite && sessionRate > 0) ? max(44_100, sessionRate) : 48_000
        let frameCount = AVAudioFrameCount(max(1, Int(hwRate.rounded())))
        guard let format = AVAudioFormat(standardFormatWithSampleRate: hwRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            activeMode = .off
            isStandbyActive = false
            return
        }
        buffer.frameLength = frameCount
        if let channelData = buffer.floatChannelData {
            for index in 0..<Int(frameCount) {
                channelData[0][index] = 0.0
            }
        }

        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        newEngine.attach(newPlayer)
        newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: format)
        // Exact digital zero samples at unity gain so iOS/CoreAudio keeps the graph scheduled without emitting sound.
        newPlayer.volume = 1.0
        newEngine.mainMixerNode.outputVolume = 1.0
        newEngine.prepare()

        do {
            try newEngine.start()
            newPlayer.scheduleBuffer(buffer, at: nil, options: [.loops])
            newPlayer.play()
        } catch {
            print("BackgroundStandbyAudio engine start error (\(mode)): \(error)")
            newPlayer.stop()
            newEngine.stop()
            activeMode = .off
            isStandbyActive = false
            return
        }

        engine = newEngine
        playerNode = newPlayer
        engineSampleRate = hwRate
        activeMode = mode
        isStandbyActive = true

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleStandbyRestart(delay: 0.25)
            }
        }
    }

    private func stopStandbyEngineOnly() {
        restartWork?.cancel()
        restartWork = nil

        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }

        if let playerNode {
            playerNode.stop()
            self.playerNode = nil
        }
        if let engine {
            engine.stop()
            self.engine = nil
        }
        engineSampleRate = 0
        activeMode = .off
        isStandbyActive = false
    }

    private func stopStandbyForActivePlayback() {
        let needsReconfigure = isStandbyActive || activeMode != .off || configuredSessionMode != .off
        stopStandbyEngineOnly()
        configuredSessionMode = .off
        if needsReconfigure {
            AudioSessionManager.configure()
        }
    }

    private func stopStandbyWhenOff() {
        let hadSession = isStandbyActive || activeMode != .off || configuredSessionMode != .off
        stopStandbyEngineOnly()
        guard !isInterrupted else { return }
        configuredSessionMode = .off
        guard hadSession, !isActivePlaybackRunning else { return }
        AudioSessionManager.deactivateAfterStandby()
    }

    private func scheduleStandbyRestart(delay: TimeInterval) {
        guard currentDesiredMode != .off else { return }
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let targetMode = self.currentDesiredMode
                guard targetMode != .off else { return }
                let sessionRate = AVAudioSession.sharedInstance().sampleRate
                let expectedRate = (sessionRate.isFinite && sessionRate > 0) ? max(44_100, sessionRate) : 48_000
                if let engine = self.engine, engine.isRunning, self.isStandbyActive,
                   self.activeMode == targetMode, abs(self.engineSampleRate - expectedRate) < 0.5 {
                    return
                }
                self.startStandbyEngine(for: targetMode)
            }
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func observeSessionNotifications() {
        let nc = NotificationCenter.default
        interruptionObserver = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleSessionInterruption(rawType: rawType)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleSessionInterruption(rawType: rawType)
                }
            }
        }
        resetObserver = nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMediaServicesReset()
            }
        }
    }

    private func handleSessionInterruption(rawType: UInt?) {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            beginInterruption()
        case .ended:
            isInterrupted = false
            if yieldedToOtherAudio {
                // The other audio is done: the Lock Screen player comes back.
                yieldedToOtherAudio = false
                yieldRestartPending = false
                applyCastingSessionOptionsInPlace()
            }
            updateStandbyState()
        @unknown default:
            break
        }
    }

    private func handleMediaServicesReset() {
        isInterrupted = false
        stopStandbyEngineOnly()
        configuredSessionMode = .off
        if currentDesiredMode != .off {
            scheduleStandbyRestart(delay: 0.15)
        }
    }
    #endif
}
