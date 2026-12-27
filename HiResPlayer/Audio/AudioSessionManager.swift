import AVFoundation
import UIKit

/// Thin wrapper around AVAudioSession (iOS) and MacAudioHAL (macOS Catalyst):
/// configures playback category and negotiates hardware sample rate only on devices that support high rates.
enum AudioSessionManager {
    private static var session: AVAudioSession { .sharedInstance() }
    /// Route + rate pairs already retried with a session re-activation (only try that once; it interrupts audio).
    private static var retried = RateRetryMemory()
    private static let lock = NSLock()

    /// What this device is called in plain text: "iPhone", "iPad" (or "Mac").
    static var deviceWord: String {
        #if targetEnvironment(macCatalyst)
        return "Mac"
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }

    static func configure() {
        #if targetEnvironment(macCatalyst)
        // macOS manages stream routing directly via CoreAudio HAL.
        return
        #else
        do {
            let longForm = UserDefaults.standard.object(forKey: "longFormAudio") as? Bool ?? true
            try session.setCategory(.playback, mode: .default, policy: longForm ? .longFormAudio : .default, options: [])
        } catch {
            do {
                try session.setCategory(.playback, mode: .default, options: [])
            } catch {
                print("AudioSession category error: \(error)")
            }
        }
        #endif
    }

    /// Configures a mixable `.playback` session for iPad background standby without interrupting other apps.
    static func configureForBackgroundStandby() throws {
        #if targetEnvironment(macCatalyst)
        return
        #else
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        #endif
    }

    /// Configures a `.playback` session (without `.longFormAudio`) for iPhone remote casting keep-alive,
    /// keeping iPhone awake across Home Screen, Lock Screen, and app switches.
    /// By default it is mixable (`[.mixWithOthers]`): it reports an idle AirPods audio score so iPhone does not
    /// trigger `Too Many Sources (11)` AirPods Pro hijacks against Mac or iPad, and iOS shows no Lock Screen player.
    /// With `showsLockScreen` (Lock Screen Controls While Sending) it is not mixable: iOS shows the player on the
    /// Lock Screen, and AirPods may switch to the iPhone.
    static func configureForRemoteCastingKeepAlive(showsLockScreen: Bool = false) throws {
        #if targetEnvironment(macCatalyst)
        _ = showsLockScreen
        return
        #else
        try session.setCategory(.playback, mode: .default,
                                options: remoteCastingKeepAliveOptions(showsLockScreen: showsLockScreen))
        try session.setActive(true)
        #endif
    }

    /// Category options of the iPhone keep-alive while it sends music: mixable (no Lock Screen player, AirPods
    /// stay with the Mac or iPad) unless Lock Screen Controls While Sending is on.
    static func remoteCastingKeepAliveOptions(showsLockScreen: Bool) -> AVAudioSession.CategoryOptions {
        showsLockScreen ? [] : [.mixWithOthers]
    }

    /// Releases the background standby audio session and restores the standard exclusive playback category.
    static func deactivateAfterStandby() {
        #if targetEnvironment(macCatalyst)
        return
        #else
        do {
            try session.setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            print("AudioSession standby deactivate error: \(error)")
        }
        configure()
        #endif
    }

    /// Activates the session and asks for `preferredRate` (0 = keep the current rate).
    /// Returns the rate the hardware actually runs at.
    @discardableResult
    static func activate(preferredRate: Double) -> Double {
        #if targetEnvironment(macCatalyst)
        let hog = UserDefaults.standard.bool(forKey: "macHogMode")
        return MacAudioHAL.activate(preferredRate: preferredRate, hogMode: hog)
        #else
        if session.category != .playback || session.categoryOptions.contains(.mixWithOthers) {
            configure()
        }
        do {
            // Never request > 48 kHz or force session deactivation retries on 48 kHz-capped endpoints (such as USB-C EarPods).
            let safePreferred: Double
            if preferredRate > 48_000 && !outputKind.supportsHighRates {
                safePreferred = 0
            } else {
                safePreferred = preferredRate
            }

            if safePreferred > 0 && abs(session.sampleRate - safePreferred) > 0.5 {
                try? session.setPreferredSampleRate(safePreferred)
                try session.setActive(true)
                let switched = abs(session.sampleRate - safePreferred) <= 0.5
                let route = routeID
                if outputKind.supportsHighRates,
                   lock.withLock({ retried.shouldRetry(route: route, rate: safePreferred, switched: switched) }) {
                    // External USB DACs sometimes only switch clock when the session is re-activated once.
                    try? session.setActive(false, options: [])
                    try? session.setPreferredSampleRate(safePreferred)
                    try session.setActive(true)
                }
            } else {
                try session.setActive(true)
            }
        } catch {
            print("AudioSession activate error: \(error)")
        }
        return session.sampleRate
        #endif
    }

    /// A device was plugged in or out, or the media services restarted: a DAC may need its one extra
    /// re-activation again.
    static func forgetRateRetries() {
        lock.withLock { retried.forget() }
    }

    static func releaseExclusiveAccessIfNeeded() {
        #if targetEnvironment(macCatalyst)
        MacAudioHAL.releaseHogIfNeeded()
        #endif
    }

    static var isSpatialAudioOn: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        return session.currentRoute.outputs.contains { $0.isSpatialAudioEnabled }
        #endif
    }

    static var isUSBOutput: Bool {
        #if targetEnvironment(macCatalyst)
        let k = MacAudioHAL.currentOutput().kind
        return k == .usbDAC || k == .earPodsUSBC || k == .appleUSBCAdapter || k == .airPodsMaxUSB || k == .bluetoothTransmitter
        #else
        return session.currentRoute.outputs.contains { $0.portType == .usbAudio }
        #endif
    }

    /// True when the active output hardware can actually run above 48 kHz at runtime.
    static var canUseHighRates: Bool {
        #if targetEnvironment(macCatalyst)
        let kind = outputKind
        switch kind {
        case .earPodsUSBC, .appleUSBCAdapter, .airPodsMaxUSB, .bluetooth, .bluetoothTransmitter, .airPlay, .none:
            return false
        default:
            return kind.supportsHighRates || MacAudioHAL.currentOutputSupportsHighRates()
        }
        #else
        return outputKind.supportsHighRates
        #endif
    }

    /// DoP requires >= 176.4 kHz bit-transparent USB DAC transport.
    /// Never attempt DoP on 48 kHz-capped USB-C EarPods, 3.5 mm adapters, AirPods Max USB-C,
    /// built-in Mac speakers / headphone jacks, or Bluetooth transmitters.
    static var canTryDoP: Bool {
        outputKind == .usbDAC
    }

    static var isBluetoothOutput: Bool {
        #if targetEnvironment(macCatalyst)
        return MacAudioHAL.currentOutput().kind == .bluetooth
        #else
        return session.currentRoute.outputs.contains {
            $0.portType == .bluetoothA2DP || $0.portType == .bluetoothLE || $0.portType == .bluetoothHFP
        }
        #endif
    }

    static var outputKind: OutputKind {
        #if targetEnvironment(macCatalyst)
        return MacAudioHAL.currentOutput().kind
        #else
        guard let port = session.currentRoute.outputs.first else { return .none }
        return OutputKind.classify(portType: port.portType, name: port.portName, uid: port.uid)
        #endif
    }

    static var routeName: String {
        #if targetEnvironment(macCatalyst)
        return MacAudioHAL.currentOutput().name
        #else
        return session.currentRoute.outputs.first?.portName ?? "No output"
        #endif
    }

    static var outputUID: String {
        #if targetEnvironment(macCatalyst)
        return MacAudioHAL.currentOutput().uid
        #else
        return session.currentRoute.outputs.first?.uid ?? ""
        #endif
    }

    static var routeID: String {
        #if targetEnvironment(macCatalyst)
        return MacAudioHAL.currentOutput().uid
        #else
        return session.currentRoute.outputs.map { $0.uid }.joined(separator: "+")
        #endif
    }

    /// System output volume (0...1), used to pick the ISO 226 loudness contour.
    /// On Mac the hardware volume is not reported here, so return 1 (contour bypassed).
    static var outputVolume: Float {
        #if targetEnvironment(macCatalyst)
        return 1
        #else
        return session.outputVolume
        #endif
    }

    /// The system that sets the volume, as its users call it.
    static var systemWord: String {
        #if targetEnvironment(macCatalyst)
        return "macOS"
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"
        #endif
    }

    /// The system volume is below its maximum in a way that changes the samples on their way to the DAC.
    /// iOS: any volume below maximum. Mac: only the built-in speakers and headphone jack, where macOS sets the level;
    /// a USB DAC's volume is inside the DAC, after the samples arrived. The audio session always says 1 on the Mac.
    static var volumeBelowMax: Bool {
        #if targetEnvironment(macCatalyst)
        return MacAudioHAL.volumeBelowMax()
        #else
        return session.outputVolume < 0.99
        #endif
    }

    /// `volume` is nil when the device has no volume control macOS can read.
    static func macVolumeChangesSamples(builtIn: Bool, volume: Float?) -> Bool {
        guard builtIn, let volume else { return false }
        return volume < 0.99
    }
}

/// The kind of output device, with what it means for sound quality.
enum OutputKind: String, Equatable {
    case none, speaker, receiver, earPodsUSBC, appleUSBCAdapter, airPodsMaxUSB, usbDAC, bluetoothTransmitter
    case wiredHeadphones, bluetooth, airPlay, carPlay, hdmi, other

    static let transmitterOverridesKey = "transmitterOverrides"

    static let transmitterNameHints = [
        "bt11", "bta30", "qcc dongle", "bt-w", "btd 600", "btd600", "btd 700", "btd700",
        "avantree", "ldac", "aptx", "transmitter", "bluetooth",
    ]

    static func looksLikeTransmitter(_ name: String) -> Bool {
        let n = name.lowercased()
        return transmitterNameHints.contains { n.contains($0) }
    }

    static func transmitterOverride(uid: String) -> Bool? {
        guard !uid.isEmpty else { return nil }
        return (UserDefaults.standard.dictionary(forKey: transmitterOverridesKey) as? [String: Bool])?[uid]
    }

    static func classify(portType: AVAudioSession.Port, name: String, uid: String = "") -> OutputKind {
        let n = name.lowercased()
        switch portType {
        case .builtInSpeaker: return .speaker
        case .builtInReceiver: return .receiver
        case .headphones, .lineOut: return .wiredHeadphones
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: return .bluetooth
        case .airPlay: return .airPlay
        case .carAudio: return .carPlay
        case .HDMI: return .hdmi
        case .usbAudio:
            let answer = transmitterOverride(uid: uid)
            if answer == true { return .bluetoothTransmitter }
            if n.contains("earpods") { return .earPodsUSBC }
            if n.contains("airpods max") { return .airPodsMaxUSB }
            if n.contains("usb-c to 3.5") || n.contains("headphone jack adapter") || n.contains("usb-c to headphone") {
                return .appleUSBCAdapter
            }
            if answer == nil && looksLikeTransmitter(n) { return .bluetoothTransmitter }
            return .usbDAC
        default: return .other
        }
    }

    var label: String {
        switch self {
        case .none: return "No output"
        case .speaker:
            #if targetEnvironment(macCatalyst)
            return "Mac speakers"
            #else
            return "\(AudioSessionManager.deviceWord) speaker"
            #endif
        case .receiver: return "\(AudioSessionManager.deviceWord) earpiece"
        case .earPodsUSBC: return "EarPods (USB-C)"
        case .appleUSBCAdapter: return "Apple USB-C to 3.5 mm adapter"
        case .airPodsMaxUSB: return "AirPods Max (USB-C cable)"
        case .usbDAC: return "USB DAC"
        case .bluetoothTransmitter: return "Bluetooth transmitter (USB)"
        case .wiredHeadphones: return "Wired headphones"
        case .bluetooth: return "Bluetooth"
        case .airPlay: return "AirPlay"
        case .carPlay: return "Car audio"
        case .hdmi: return "HDMI / DisplayPort"
        case .other: return "Other output"
        }
    }

    var note: String {
        switch self {
        case .earPodsUSBC:
            return "Wired and lossless (24-bit / up to 48 kHz). Higher-rate PCM and DSD are cleanly converted down without DoP noise."
        case .appleUSBCAdapter:
            return "Lossless wired output (up to 24-bit / 48 kHz on Apple's adapter)."
        case .airPodsMaxUSB:
            return "Lossless over the USB-C cable, at up to 24-bit / 48 kHz."
        case .usbDAC:
            return "External DAC: switches to each file's own sample rate so hi-res PCM and DSD (via DoP) can play untouched."
        case .bluetoothTransmitter:
            return "Receives PCM at the file's rate (no DoP, no upsampling), then re-encodes with its Bluetooth codec (LDAC, aptX or AAC)."
        case .bluetooth:
            return "Bluetooth is re-encoded to AAC by the system. Use USB-C for lossless."
        case .airPlay:
            return "AirPlay sends 44.1/48 kHz audio to the receiver."
        case .speaker, .receiver:
            #if targetEnvironment(macCatalyst)
            return "Built-in Mac speakers (auto-matches up to 96 kHz on Apple Silicon Macs)."
            #else
            return "Built-in speaker runs at 48 kHz."
            #endif
        case .wiredHeadphones:
            #if targetEnvironment(macCatalyst)
            return "Mac headphone jack (supports high-impedance loads and up to 96 kHz in Audio MIDI Setup)."
            #else
            return "Wired analog output; system sets the rate (usually 48 kHz)."
            #endif
        case .carPlay, .hdmi, .other:
            return "System manages the sample rate for this output."
        case .none:
            return ""
        }
    }

    /// True only when the endpoint can negotiate > 48 kHz hi-res sample rates (external USB DACs, or Mac headphone jack).
    var supportsHighRates: Bool {
        #if targetEnvironment(macCatalyst)
        return self == .usbDAC || self == .wiredHeadphones
        #else
        return self == .usbDAC
        #endif
    }

    var isLossyWireless: Bool { self == .bluetooth || self == .bluetoothTransmitter }

    /// Personal outputs where iPhone volume directly controls listening SPL (eligible for ISO 226:2023 adaptive loudness).
    /// Strictly false for USB DACs and USB Bluetooth transmitters.
    var supportsAdaptiveLoudness: Bool {
        switch self {
        case .bluetooth, .earPodsUSBC, .appleUSBCAdapter, .airPodsMaxUSB, .wiredHeadphones, .speaker:
            return true
        case .usbDAC, .bluetoothTransmitter, .airPlay, .carPlay, .hdmi, .receiver, .other, .none:
            return false
        }
    }
}

/// Remembers which route and rate already had the extra session re-activation some USB DACs need to switch clock.
struct RateRetryMemory {
    private var tried: Set<String> = []

    /// True when the re-activation should run now: the first switch didn't work, and this route and rate
    /// weren't retried since the output last changed. A switch that worked is not remembered.
    mutating func shouldRetry(route: String, rate: Double, switched: Bool) -> Bool {
        guard !switched else { return false }
        return tried.insert("\(route)@\(rate)").inserted
    }

    mutating func forget() { tried.removeAll() }
}
