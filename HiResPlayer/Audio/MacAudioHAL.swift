import Foundation
#if targetEnvironment(macCatalyst)
import CoreAudio

/// Native macOS CoreAudio Hardware Abstraction Layer bridge for Mac Catalyst ("Optimize for Mac").
/// Probes `kAudioDevicePropertyAvailableNominalSampleRates` before switching `kAudioDevicePropertyNominalSampleRate`
/// and supports opt-in Exclusive Mode (`kAudioDevicePropertyHogMode`) on external USB DACs.
enum MacAudioHAL {
    private static let lock = NSLock()
    private static var hoggedDeviceID: AudioDeviceID = kAudioObjectUnknown

    struct DeviceSnapshot {
        let id: AudioDeviceID
        let name: String
        let uid: String
        let transport: UInt32
        let sampleRate: Double
        let kind: OutputKind
    }

    static func currentOutput() -> DeviceSnapshot {
        let devID = defaultOutputDeviceID()
        guard devID != kAudioObjectUnknown else {
            return DeviceSnapshot(id: kAudioObjectUnknown, name: "No output", uid: "", transport: 0, sampleRate: 48_000, kind: .none)
        }
        let name = stringProperty(devID, selector: kAudioObjectPropertyName) ?? "Mac Audio Output"
        let uid = stringProperty(devID, selector: kAudioDevicePropertyDeviceUID) ?? "mac-\(devID)"
        let transport = uint32Property(devID, selector: kAudioDevicePropertyTransportType) ?? 0
        let rate = float64Property(devID, selector: kAudioDevicePropertyNominalSampleRate) ?? 48_000
        let kind = classifyMacDevice(name: name, uid: uid, transport: transport)
        return DeviceSnapshot(id: devID, name: name, uid: uid, transport: transport, sampleRate: rate, kind: kind)
    }

    static func classifyMacDevice(name: String, uid: String, transport: UInt32) -> OutputKind {
        let n = name.lowercased()
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn:
            return n.contains("headphone") ? .wiredHeadphones : .speaker
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        case kAudioDeviceTransportTypeAirPlay:
            return .airPlay
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return .hdmi
        case kAudioDeviceTransportTypeUSB:
            if OutputKind.transmitterOverride(uid: uid) == true { return .bluetoothTransmitter }
            if n.contains("earpods") { return .earPodsUSBC }
            if n.contains("airpods max") { return .airPodsMaxUSB }
            if n.contains("usb-c to 3.5") || n.contains("headphone jack adapter") { return .appleUSBCAdapter }
            if OutputKind.transmitterOverride(uid: uid) == nil && OutputKind.looksLikeTransmitter(n) {
                return .bluetoothTransmitter
            }
            return .usbDAC
        default:
            return .other
        }
    }

    /// Built-in speakers or headphone jack set below their maximum volume (see `AudioSessionManager.volumeBelowMax`).
    static func volumeBelowMax() -> Bool {
        let device = defaultOutputDeviceID()
        guard device != kAudioObjectUnknown else { return false }
        return AudioSessionManager.macVolumeChangesSamples(
            builtIn: uint32Property(device, selector: kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn,
            volume: outputVolumeScalar(device))
    }

    /// The volume slider (0...1): the main control, or the louder of the left and right ones.
    static func outputVolumeScalar(_ device: AudioDeviceID) -> Float? {
        if let main = volumeScalar(device, element: kAudioObjectPropertyElementMain) { return main }
        return [1, 2].compactMap { volumeScalar(device, element: $0) }.max()
    }

    private static func volumeScalar(_ device: AudioDeviceID, element: AudioObjectPropertyElement) -> Float? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(device, &addr) else { return nil }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    /// Law 1: Probe `kAudioDevicePropertyAvailableNominalSampleRates` at runtime before requesting a rate change.
    static func availableRateRanges(device: AudioDeviceID) -> [ClosedRange<Double>] {
        guard device != kAudioObjectUnknown else { return [] }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioValueRange>.stride
        var ranges = [AudioValueRange](repeating: AudioValueRange(mMinimum: 0, mMaximum: 0), count: count)
        let status = ranges.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, base)
        }
        guard status == noErr else { return [] }
        return ranges.map { ($0.mMinimum - 0.5)...($0.mMaximum + 0.5) }
    }

    static func supportsNominalRate(_ rate: Double, device: AudioDeviceID) -> Bool {
        availableRateRanges(device: device).contains { $0.contains(rate) }
    }

    /// True when the active CoreAudio output device advertises nominal rates above 48 kHz
    /// (e.g., Apple Silicon MacBook Pro speakers up to 96 kHz, 3.5 mm jack up to 96 kHz, external USB DACs).
    static func currentOutputSupportsHighRates() -> Bool {
        let snap = currentOutput()
        guard snap.id != kAudioObjectUnknown else { return false }
        return availableRateRanges(device: snap.id).contains { $0.upperBound > 48_000.5 }
    }

    /// Output latency (device + stream + safety offset in seconds) beyond CoreAudio's scheduled IO `mHostTime`.
    static func outputLatencySeconds() -> Double {
        let snap = currentOutput()
        guard snap.id != kAudioObjectUnknown else { return 0 }
        let rate = max(1.0, snap.sampleRate)
        let devLatency = uint32Property(snap.id, selector: kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeOutput) ?? 0
        let safetyOffset = uint32Property(snap.id, selector: kAudioDevicePropertySafetyOffset, scope: kAudioObjectPropertyScopeOutput) ?? 0
        let streamLatency = firstOutputStreamID(snap.id).flatMap {
            uint32Property($0, selector: kAudioStreamPropertyLatency, scope: kAudioObjectPropertyScopeGlobal)
        } ?? 0
        return Double(devLatency + streamLatency + safetyOffset) / rate
    }

    @discardableResult
    static func activate(preferredRate: Double, hogMode: Bool) -> Double {
        let snap = currentOutput()
        guard snap.id != kAudioObjectUnknown else { return 48_000 }

        // Manage Exclusive Hog Mode only on external USB DACs when requested
        if hogMode && snap.kind == .usbDAC {
            acquireHogIfNeeded(device: snap.id)
        } else {
            releaseHogIfNeeded()
        }

        guard preferredRate > 0, abs(snap.sampleRate - preferredRate) > 0.5 else {
            return snap.sampleRate
        }
        guard supportsNominalRate(preferredRate, device: snap.id) else {
            return snap.sampleRate
        }

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var target = Float64(preferredRate)
        let size = UInt32(MemoryLayout<Float64>.size)
        let err = AudioObjectSetPropertyData(snap.id, &addr, 0, nil, size, &target)
        if err == noErr {
            // Up to 500 ms: some USB DACs take 200-500 ms to relock their clock at a new rate.
            for _ in 0..<50 {
                let nowRate = float64Property(snap.id, selector: kAudioDevicePropertyNominalSampleRate) ?? snap.sampleRate
                if abs(nowRate - preferredRate) < 0.5 { return nowRate }
                usleep(10_000)
            }
        }
        return float64Property(snap.id, selector: kAudioDevicePropertyNominalSampleRate) ?? snap.sampleRate
    }

    static func acquireHogIfNeeded(device: AudioDeviceID) {
        lock.lock()
        defer { lock.unlock() }
        if hoggedDeviceID == device, hogOwner(of: device) == getpid() { return }
        if hoggedDeviceID != kAudioObjectUnknown {
            if hogOwner(of: hoggedDeviceID) == getpid() { toggleHog(on: hoggedDeviceID) }
            hoggedDeviceID = kAudioObjectUnknown
        }
        // Setting kAudioDevicePropertyHogMode toggles: only ask when nobody owns the device. If CoreAudio
        // already gave it to us (non-mixable output) or another app holds it, leave it alone.
        guard hogOwner(of: device) == -1 else { return }
        if toggleHog(on: device) == getpid() {
            hoggedDeviceID = device
        }
    }

    static func releaseHogIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard hoggedDeviceID != kAudioObjectUnknown else { return }
        // Only toggle when we really own it, or the toggle would take it back.
        if hogOwner(of: hoggedDeviceID) == getpid() { toggleHog(on: hoggedDeviceID) }
        hoggedDeviceID = kAudioObjectUnknown
    }

    private static func hogAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    /// The process that owns the device exclusively, -1 if nobody does, nil if it can't be read.
    private static func hogOwner(of device: AudioDeviceID) -> pid_t? {
        var addr = hogAddress()
        var pid: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &pid) == noErr ? pid : nil
    }

    /// Setting Hog Mode ignores the value passed and toggles our ownership (AudioHardware.h).
    /// Returns the new owner, or nil on error.
    @discardableResult
    private static func toggleHog(on device: AudioDeviceID) -> pid_t? {
        var addr = hogAddress()
        var pid = getpid()
        let size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectSetPropertyData(device, &addr, 0, nil, size, &pid) == noErr ? pid : nil
    }

    private static func defaultOutputDeviceID() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        return status == noErr ? devID : kAudioObjectUnknown
    }

    private static func stringProperty(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &cfStr) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        guard status == noErr, let unwrapped = cfStr?.takeRetainedValue() else { return nil }
        return unwrapped as String
    }

    private static func uint32Property(
        _ id: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr ? val : nil
    }

    private static func firstOutputStreamID(_ device: AudioDeviceID) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioObjectID>.size) else { return nil }
        let count = Int(size) / MemoryLayout<AudioObjectID>.stride
        var streams = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        let status = streams.withUnsafeMutableBytes { buf -> OSStatus in
            guard let base = buf.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, base)
        }
        guard status == noErr else { return nil }
        return streams.first { $0 != kAudioObjectUnknown }
    }

    private static func float64Property(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr ? Double(val) : nil
    }
}
#endif
