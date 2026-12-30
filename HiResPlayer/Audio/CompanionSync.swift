import Foundation
import CryptoKit
import Network
import Observation
import UIKit
import os

/// Hi-Res Connect connection events (connect, drop and why, rejoin, time-outs, stops and why). No song or network
/// names go in here: only device kinds, short ids and reasons.
let companionConnectLog = Logger(subsystem: "com.example.apexhiresplayer", category: "connect")

/// Serialized lyric line sent from iPhone to Receiver (Mac / iPad) for synced mirror display and tap-to-seek.
struct CompanionLyricLine: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    let time: Double?
    let text: String
}

/// Complete synced or plain lyrics payload accompanying a Now Playing snapshot.
struct CompanionLyricsPayload: Codable, Equatable, Sendable {
    var isSynced: Bool
    var source: String
    var lines: [CompanionLyricLine]

    init(isSynced: Bool, source: String, lines: [CompanionLyricLine]) {
        self.isSynced = isSynced
        self.source = source
        self.lines = lines
    }

    init(lyrics: Lyrics) {
        self.isSynced = lyrics.isSynced
        self.source = lyrics.source
        self.lines = lyrics.lines.map { CompanionLyricLine(id: $0.id, time: $0.time, text: $0.text) }
    }

    /// Binary search for the active lyric line at `seconds` (matching local `Lyrics.activeLine`).
    func activeLine(at seconds: Double) -> Int? {
        guard isSynced, !lines.isEmpty else { return nil }
        var low = 0
        var high = lines.count - 1
        var found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if (lines[mid].time ?? 0) <= seconds {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }
}

enum CompanionDeviceKind: String, Codable, Equatable, Sendable {
    case mac
    case ipad
    case iphone
}

/// Represents a connected Receiver device (Mac or iPad) visible to the iPhone Sender.
struct CompanionPeerInfo: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var kind: CompanionDeviceKind

    var symbolName: String {
        switch kind {
        case .mac: return "desktopcomputer"
        case .ipad: return "ipad"
        case .iphone: return "iphone"
        }
    }
}

/// Live audio output route & playback status reported by a connected Receiver (Mac / iPad).
struct CompanionPeerLiveStatus: Equatable, Hashable, Sendable {
    let routeName: String
    let routeSummary: String
    let outputRate: Double
    let isBitPerfect: Bool
    let isDoP: Bool
    let isBluetooth: Bool
    let isPlaying: Bool
}

/// Deterministic reconciliation action for receiver-side direct playback when an authoritative snapshot arrives.
enum SnapshotReconciliationAction: Equatable, Sendable {
    case none
    case pauseLocal
    case stopLocal
}

/// Wire payloads exchanged over local Bonjour (`_hiresplayer._tcp`) between iPhone (publisher) and Receivers (Mac / iPad).
struct CompanionNowPlayingSnapshot: Codable, Equatable, Sendable {
    var deviceName: String
    var trackHash: String
    var title: String
    var artist: String
    var album: String
    var qualityLabel: String
    var formatDetail: String
    var routeSummary: String
    var isPlaying: Bool
    var duration: Double
    var anchorPosition: Double
    var anchorTimestamp: Double
    var shuffle: Bool
    var repeatMode: RepeatMode
    var isDirectHiResStream: Bool
    var activeDirectReceiverName: String?
    var isBitPerfect: Bool
    var artworkJPEG: Data?
    var lyrics: CompanionLyricsPayload?
    /// Sent by build 14+. Optional so older apps still decode the snapshot (missing key = nil).
    var isMultiRoomSynced: Bool?

    /// True when the sender streams to more than one receiver. Falls back to the old name test for older senders.
    var isMultiRoom: Bool {
        isMultiRoomSynced ?? (activeDirectReceiverName?.contains(" + ") == true)
    }

    init(
        deviceName: String,
        trackHash: String,
        title: String,
        artist: String,
        album: String,
        qualityLabel: String,
        formatDetail: String = "",
        routeSummary: String,
        isPlaying: Bool,
        duration: Double,
        anchorPosition: Double,
        anchorTimestamp: Double,
        shuffle: Bool = false,
        repeatMode: RepeatMode = .off,
        isDirectHiResStream: Bool = false,
        activeDirectReceiverName: String? = nil,
        isBitPerfect: Bool = false,
        artworkJPEG: Data? = nil,
        lyrics: CompanionLyricsPayload? = nil,
        isMultiRoomSynced: Bool? = nil
    ) {
        self.deviceName = deviceName
        self.trackHash = trackHash
        self.title = title
        self.artist = artist
        self.album = album
        self.qualityLabel = qualityLabel
        self.formatDetail = formatDetail
        self.routeSummary = routeSummary
        self.isPlaying = isPlaying
        self.duration = duration
        self.anchorPosition = anchorPosition
        self.anchorTimestamp = anchorTimestamp
        self.shuffle = shuffle
        self.repeatMode = repeatMode
        self.isDirectHiResStream = isDirectHiResStream
        self.activeDirectReceiverName = activeDirectReceiverName
        self.isBitPerfect = isBitPerfect
        self.artworkJPEG = artworkJPEG
        self.lyrics = lyrics
        self.isMultiRoomSynced = isMultiRoomSynced
    }

    /// Computes live playback position from anchor timestamp without 4 Hz network polling.
    func interpolatedPosition(at nowEpoch: Double = Date().timeIntervalSince1970) -> Double {
        guard isPlaying else { return min(max(0, anchorPosition), max(0, duration)) }
        let elapsed = max(0, nowEpoch - anchorTimestamp)
        let raw = anchorPosition + elapsed
        return duration > 0 ? min(raw, duration) : raw
    }
}

/// Metadata header announcing an untouched original audio file stream from iPhone -> Receiver ("Hi-Res Connect").
struct CompanionDirectTrackOffer: Codable, Equatable, Sendable {
    var streamID: UUID
    var trackHash: String
    var cacheKey: String
    var fileExtension: String
    var fileSize: Int64
    var title: String
    var artist: String
    var album: String
    var formatName: String
    var formatDetail: String
    var qualityLabel: String
    var duration: Double
    var sampleRate: Double
    var bitDepth: Int?
    var channels: Int
    var cueStart: Double?
    var cueEnd: Double?
    var startPosition: Double
    var paused: Bool
    var waitForSyncStart: Bool
    /// Level the sender chose for a DSD song (Auto DSD gain). Sent by build 18+; missing = nil.
    var dsdGainDB: Double?

    init(
        streamID: UUID,
        trackHash: String,
        cacheKey: String,
        fileExtension: String,
        fileSize: Int64,
        title: String,
        artist: String,
        album: String,
        formatName: String,
        formatDetail: String,
        qualityLabel: String,
        duration: Double,
        sampleRate: Double,
        bitDepth: Int?,
        channels: Int,
        cueStart: Double?,
        cueEnd: Double?,
        startPosition: Double,
        paused: Bool,
        waitForSyncStart: Bool = false,
        dsdGainDB: Double? = nil
    ) {
        self.streamID = streamID
        self.trackHash = trackHash
        self.cacheKey = cacheKey
        self.fileExtension = fileExtension
        self.fileSize = fileSize
        self.title = title
        self.artist = artist
        self.album = album
        self.formatName = formatName
        self.formatDetail = formatDetail
        self.qualityLabel = qualityLabel
        self.duration = duration
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.channels = channels
        self.cueStart = cueStart
        self.cueEnd = cueEnd
        self.startPosition = startPosition
        self.paused = paused
        self.waitForSyncStart = waitForSyncStart
        self.dsdGainDB = dsdGainDB
    }
}

/// Real-time playback state & signal-path status reported from Receiver (Mac / iPad) -> iPhone during Hi-Res Connect.
struct CompanionMacPlaybackState: Codable, Equatable, Sendable {
    var streamID: UUID
    var isPlaying: Bool
    var position: Double
    var duration: Double
    var outputRate: Double
    var isBitPerfect: Bool
    var isDoP: Bool
    var routeSummary: String
    var reportedAtEpoch: Double?
    let routeName: String?
    let isBluetooth: Bool?

    init(
        streamID: UUID,
        isPlaying: Bool,
        position: Double,
        duration: Double,
        outputRate: Double,
        isBitPerfect: Bool,
        isDoP: Bool,
        routeSummary: String,
        reportedAtEpoch: Double? = nil,
        routeName: String? = nil,
        isBluetooth: Bool? = nil
    ) {
        self.streamID = streamID
        self.isPlaying = isPlaying
        self.position = position
        self.duration = duration
        self.outputRate = outputRate
        self.isBitPerfect = isBitPerfect
        self.isDoP = isDoP
        self.routeSummary = routeSummary
        self.reportedAtEpoch = reportedAtEpoch
        self.routeName = routeName
        self.isBluetooth = isBluetooth
    }
}

enum CompanionDirectControl: Codable, Equatable, Sendable {
    case pause
    case resume
    case seek(Double)
    case stop
    /// `streamID` (build 23+) names the file the start belongs to: a receiver ignores a start for a stream it has
    /// not loaded, so a late file never restarts the previous song. Missing (older senders) = nil.
    case startSynced(position: Double, atLocalEpoch: Double, streamID: UUID? = nil)
}

enum CompanionRemoteCommand: Codable, Equatable, Sendable {
    case togglePlayPause
    case nextTrack
    case previousTrack
    case seek(Double)
    case toggleShuffle
    case cycleRepeat
    case enableDirectHiRes(Bool)
    case joinDirectHiRes
    case leaveDirectHiRes
    case resyncMultiRoom
    case directTrackFinished(UUID)
    case macSwitchedToLocal
}

enum CompanionWireMessage: Codable, Equatable, Sendable {
    case hello(deviceName: String)
    /// `receiverID` (build 23+) stays the same across reconnects and launches, so the iPhone can put a receiver that
    /// dropped out back into its group. Missing (older receivers) = nil: the iPhone falls back to name and kind.
    case helloPeer(deviceName: String, kind: CompanionDeviceKind, receiverID: String? = nil)
    case clockPing(id: UUID, senderEpoch: Double)
    case clockPong(id: UUID, senderEpoch: Double, receiverEpoch: Double)
    case directStreamReady(UUID)
    case snapshot(CompanionNowPlayingSnapshot)
    case clearNowPlaying
    case command(CompanionRemoteCommand)
    case directStreamStart(CompanionDirectTrackOffer)
    case directStreamEnd(UUID)
    case directStreamAbort(UUID)
    case directStreamSkipUpload(UUID)
    case directControl(CompanionDirectControl)
    case macPlaybackState(CompanionMacPlaybackState)
    case peerRouteInfo(routeName: String, isBluetooth: Bool)

    static let binaryAudioChunkTag: UInt8 = 0x02

    static func encodeFrame(_ message: CompanionWireMessage) throws -> Data {
        let payload = try JSONEncoder().encode(message)
        var lengthBE = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &lengthBE, count: 4)
        frame.append(payload)
        return frame
    }

    /// Encodes a raw binary file chunk frame: `[4-byte length][0x02][16-byte stream UUID][raw bytes]`.
    static func encodeAudioChunk(streamID: UUID, data: Data) -> Data {
        let bodyLen = 1 + 16 + data.count
        var lengthBE = UInt32(bodyLen).bigEndian
        var frame = Data(capacity: 4 + bodyLen)
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(binaryAudioChunkTag)
        var rawUUID = streamID.uuid
        withUnsafeBytes(of: &rawUUID) { frame.append(contentsOf: $0) }
        frame.append(data)
        return frame
    }

    /// Build 31: the body of one app message (what a sealed record carries).
    static func encodeBody(_ message: CompanionWireMessage) throws -> Data {
        try JSONEncoder().encode(message)
    }

    /// Build 31: an audio chunk's body: `[0x02][16-byte stream UUID][raw bytes]`.
    static func audioChunkBody(streamID: UUID, data: Data) -> Data {
        var body = Data(capacity: 17 + data.count)
        body.append(binaryAudioChunkTag)
        var rawUUID = streamID.uuid
        withUnsafeBytes(of: &rawUUID) { body.append(contentsOf: $0) }
        body.append(data)
        return body
    }

    /// One frame's body: an audio chunk or a JSON message. Nil when it is neither.
    static func decodeBody(_ slice: Data, decoder: JSONDecoder = JSONDecoder()) -> CompanionWireFrame? {
        if slice.first == binaryAudioChunkTag {
            guard slice.count >= 17 else { return nil }
            let uuidBytes = slice.subdata(in: (slice.startIndex + 1)..<(slice.startIndex + 17))
            let uuid: UUID? = uuidBytes.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: uuid_t.self).baseAddress else { return nil }
                return UUID(uuid: ptr.pointee)
            }
            guard let uuid else { return nil }
            return .audioChunk(streamID: uuid, data: Data(slice.dropFirst(17)))
        }
        return (try? decoder.decode(CompanionWireMessage.self, from: slice)).map { .message($0) }
    }

    /// Convenience extractor returning decoded JSON control/metadata messages.
    static func extractFrames(from buffer: inout Data) -> [CompanionWireMessage] {
        extractWireFrames(from: &buffer).compactMap { frame in
            if case .message(let msg) = frame { return msg }
            return nil
        }
    }

    /// Extracts both JSON control messages and raw `0x02` binary audio chunks from a rolling TCP buffer.
    static func extractWireFrames(from buffer: inout Data) -> [CompanionWireFrame] {
        var corrupt = false
        return extractWireFrames(from: &buffer, corrupt: &corrupt)
    }

    /// `corrupt` becomes true when a header is invalid (length 0 or > 4 MB). The rest of that TCP stream can't be
    /// trusted, so the caller must close the connection (it reconnects) instead of reading on.
    static func extractWireFrames(from buffer: inout Data, corrupt: inout Bool) -> [CompanionWireFrame] {
        var decoded: [CompanionWireFrame] = []
        let decoder = JSONDecoder()
        while buffer.count >= 4 {
            let len: UInt32 = buffer.prefix(4).withUnsafeBytes { raw in
                raw.loadUnaligned(as: UInt32.self).bigEndian
            }
            let bodyLen = Int(len)
            if bodyLen <= 0 || bodyLen > 4_000_000 {
                buffer.removeAll()
                corrupt = true
                break
            }
            guard buffer.count >= 4 + bodyLen else { break }
            let start = buffer.startIndex + 4
            let slice = Data(buffer[start..<(start + bodyLen)])
            buffer.removeSubrange(buffer.startIndex..<(start + bodyLen))

            if let frame = decodeBody(slice, decoder: decoder) {
                decoded.append(frame)
            }
        }
        return decoded
    }
}

enum CompanionWireFrame: Equatable, Sendable {
    case message(CompanionWireMessage)
    case audioChunk(streamID: UUID, data: Data)
}

/// Receivers that dropped out of the iPhone's group without anyone stopping them. The iPhone puts such a receiver
/// back when it says hello again, for 10 minutes, unless the group was changed or stopped meanwhile.
struct CompanionRejoinBook: Equatable, Sendable {
    struct Member: Equatable, Sendable {
        let key: String
        let name: String
        let kind: CompanionDeviceKind
        let droppedAt: Double
    }

    static let memorySeconds: Double = 600

    private(set) var members: [String: Member] = [:]

    mutating func recordDrop(key: String, name: String, kind: CompanionDeviceKind, at now: Double) {
        members[key] = Member(key: key, name: name, kind: kind, droppedAt: now)
    }

    mutating func forget(_ key: String) { members.removeValue(forKey: key) }
    mutating func forgetAll() { members.removeAll() }

    mutating func expire(now: Double) {
        members = members.filter { now - $0.value.droppedAt <= Self.memorySeconds }
    }

    /// Only while the iPhone still streams (Hi-Res Direct on, a song loaded), and within the memory time.
    func shouldRejoin(key: String, now: Double, isStreaming: Bool) -> Bool {
        guard isStreaming, let member = members[key] else { return false }
        return now - member.droppedAt <= Self.memorySeconds
    }

    func reconnecting(now: Double) -> [Member] {
        members.values
            .filter { now - $0.droppedAt <= Self.memorySeconds }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// The synced start of a new song on two or more receivers. Each receiver starts when it has the file: the ones that
/// are ready start together, at the latest 10 s after the first one was ready; the others join at the live position.
struct CompanionSyncBarrier: Equatable, Sendable {
    static let waitAfterFirstReadySeconds: Double = 10

    let streamID: UUID
    private(set) var targets: Set<String>
    private(set) var ready: Set<String> = []
    private(set) var firstReadyEpoch: Double?
    var position: Double

    init(streamID: UUID, targets: Set<String>, position: Double) {
        self.streamID = streamID
        self.targets = targets
        self.position = position
    }

    mutating func markReady(_ peerID: String, at now: Double) {
        guard targets.contains(peerID) else { return }
        ready.insert(peerID)
        if firstReadyEpoch == nil { firstReadyEpoch = now }
    }

    mutating func remove(_ peerID: String) {
        targets.remove(peerID)
        ready.remove(peerID)
    }

    /// Nobody is ready: nothing to start (a start then would play the previous song or nothing).
    func shouldFire(now: Double) -> Bool {
        guard let first = firstReadyEpoch, !ready.isEmpty else { return false }
        return targets.isSubset(of: ready) || now - first >= Self.waitAfterFirstReadySeconds
    }

    /// Receivers that were not ready at the start: each starts at the live position when it is.
    var late: Set<String> { targets.subtracting(ready) }
}

/// iPhone: pings the receivers it streams to every 5 s from its own queue, so a busy or throttled main thread can't
/// make a receiver think the iPhone is gone. A receiver answers each ping with a pong (activity for the iPhone too).
final class CompanionPingPump: @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [CompanionSecureChannel] = []
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.example.apexhiresplayer.companion.ping", qos: .userInitiated)

    /// Empty: the timer stops.
    func setTargets(_ targets: [CompanionSecureChannel], interval: Double) {
        lock.lock()
        connections = targets
        let needsTimer = !targets.isEmpty
        if needsTimer && timer == nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(250))
            t.setEventHandler { [weak self] in self?.fire() }
            timer = t
            t.resume()
        } else if !needsTimer, let t = timer {
            timer = nil
            t.cancel()
        }
        lock.unlock()
    }

    private func fire() {
        lock.lock()
        let targets = connections
        lock.unlock()
        guard !targets.isEmpty,
              let body = try? CompanionWireMessage.encodeBody(.clockPing(id: CompanionSyncService.livenessPingID,
                                                                         senderEpoch: Date().timeIntervalSince1970))
        else { return }
        for channel in targets {
            channel.sendApp(body)
        }
    }
}

/// A pairing waiting for this person: who asks, and the code both screens show.
struct CompanionPairingPrompt: Equatable, Sendable {
    var connectionID: String
    var name: String
    var kind: CompanionDeviceKind
    var code: String
    /// The other person already tapped Pair.
    var peerConfirmed = false
    /// This person tapped Pair and waits for the other.
    var localConfirmed = false

    /// "123 456", easier to compare.
    var spacedCode: String { String(code.prefix(3)) + " " + String(code.suffix(3)) }
    /// VoiceOver reads the digits one by one.
    var spokenCode: String { code.map(String.init).joined(separator: " ") }

    var symbolName: String {
        switch kind {
        case .mac: return "desktopcomputer"
        case .ipad: return "ipad"
        case .iphone: return "iphone"
        }
    }
}

/// Mac / iPad: an iPhone seen on the Wi-Fi.
struct CompanionNearbyPhone: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var fingerprint: String?
    /// Build 30 or older: it can't pair until it is updated.
    var isOutdated: Bool
    var isPaired: Bool
}

private final class BackgroundTaskTokenBox: @unchecked Sendable {
    var id: UIBackgroundTaskIdentifier = .invalid
}

@MainActor
@Observable
final class CompanionSyncService {
    static let shared = CompanionSyncService()
    static let bonjourType = "_hiresplayer._tcp"

    static var currentDeviceKind: CompanionDeviceKind {
        #if targetEnvironment(macCatalyst)
        return .mac
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? .ipad : .iphone
        #endif
    }

    /// Human-friendly name for this device (uses real Mac hostname instead of Catalyst's bogus `"iPad"`).
    static var localDeviceName: String {
        #if targetEnvironment(macCatalyst)
        var raw = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.lowercased().hasSuffix(".local") {
            raw = String(raw.dropLast(6))
        }
        let cleaned = raw.replacingOccurrences(of: "-", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty && cleaned.lowercased() != "localhost" {
            return cleaned
        }
        return "Mac"
        #else
        return UIDevice.current.name
        #endif
    }

    /// Mac Catalyst and iPad act as Companion Receivers; iPhone acts as the Sender.
    static var isReceiverDevice: Bool {
        currentDeviceKind == .mac || currentDeviceKind == .ipad
    }

    nonisolated static var directCacheDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("HiResConnect", isDirectory: true)
    }

    /// Populated on Receiver (Mac / iPad) when an iPhone on the same Wi-Fi / USB network is playing.
    private(set) var remoteSnapshot: CompanionNowPlayingSnapshot?
    /// Decoded `UIImage` cached only when `artworkJPEG` changes so 30 Hz animations never re-decode JPEGs.
    private(set) var remoteArtworkImage: UIImage?
    private(set) var isConnectedToPeer = false
    private(set) var connectedPeerName: String?
    private(set) var connectionStatusText = "Starting Hi-Res Connect…"

    /// Connected Receivers visible on iPhone (sorted deterministic Mac-first, then alphabetical).
    private(set) var connectedReceivers: [CompanionPeerInfo] = []
    /// Live output route & playback status reported per connected receiver ID.
    private(set) var peerLiveStatusByID: [String: CompanionPeerLiveStatus] = [:]
    /// Cached rounded RTT in milliseconds per peer ID for SwiftUI observation.
    private var peerRTTMillisecondsByID: [String: Int] = [:]
    /// Active Hi-Res Direct Receiver IDs on iPhone (supports single device OR simultaneous Mac + iPad).
    private(set) var activeDirectPeerIDs: Set<String> = []

    var activeDirectPeerID: String? {
        activeDirectPeerIDs.sorted().first
    }

    var activeDirectPeerNames: [String] {
        connectedReceivers.filter { activeDirectPeerIDs.contains($0.id) }.map(\.name)
    }

    var activeDirectSummaryName: String {
        let names = activeDirectPeerNames
        if names.count > 1 {
            return names.joined(separator: " + ")
        }
        return names.first ?? connectedPeerName ?? connectedReceivers.first?.name ?? "Device"
    }

    var activeDirectPeerName: String? {
        if !activeDirectPeerIDs.isEmpty { return activeDirectSummaryName }
        return connectedPeerName ?? connectedReceivers.first?.name
    }

    var hasActiveMultiRoomBluetoothConflict: Bool {
        let bluetoothIDs = Set(peerLiveStatusByID.compactMap { $0.value.isBluetooth ? $0.key : nil })
        return Self.hasMultiRoomBluetoothConflict(activePeerIDs: activeDirectPeerIDs, bluetoothPeerIDs: bluetoothIDs)
    }

    var receiverLocalRouteName: String { AudioSessionManager.routeName }
    var receiverLocalIsBluetooth: Bool { AudioSessionManager.isBluetoothOutput }

    func peerRTTMilliseconds(for peerID: String) -> Int? {
        if let cached = peerRTTMillisecondsByID[peerID] {
            return cached
        }
        return peerClockOffsets[peerID].map { max(1, Int(($0.bestRTT * 1000.0).rounded())) }
    }

    /// Hi-Res Direct status observed by both iPhone and Receiver UI.
    private(set) var isReceivingDirectStream = false
    private(set) var isTransferringToMac = false
    private(set) var directTransferProgress: Double = 0
    private(set) var directTransferLabel: String = ""
    private(set) var activeOutgoingStreamID: UUID?

    /// Incremented when Receiver toolbar pill or action requests expanding Full-Window Mirror.
    private(set) var requestMirrorOpenToken = 0

    /// iPhone: group members that dropped out and will be put back when they return ("MacBook is reconnecting…").
    private(set) var reconnectingReceivers: [CompanionPeerInfo] = []
    /// macOS / iPadOS local network privacy blocks the connection right now (shown as one calm line).
    private(set) var localNetworkBlocked = false
    /// Mac: stuck connecting while Bonjour sees the iPhone, so macOS may be blocking (shown with "may").
    private(set) var localNetworkMaybeBlocked = false
    /// The line under the status: certain, a guess, or nothing.
    var localNetworkNotice: LocalNetworkBlock {
        localNetworkBlocked ? .certain : (localNetworkMaybeBlocked ? .probably : .none)
    }

    // Build 31: pairing
    /// A pairing that waits for this person to compare the code and confirm (one at a time).
    private(set) var pairingPrompt: CompanionPairingPrompt?
    /// One calm line about the last pairing or a device that was turned away (nil = nothing to say).
    private(set) var pairingNotice: String?
    /// The devices this one trusts, newest first (Options > Paired Devices).
    private(set) var pairedDevices: [CompanionTrustedDevice] = []
    /// iPhone: devices with an older app that tried to connect lately (they need the update).
    private(set) var outdatedPeerNames: [String] = []
    /// Mac / iPad: the iPhones on the Wi-Fi right now.
    private(set) var nearbyPhones: [CompanionNearbyPhone] = []
    /// iPhone: Hi-Res Connect is open on screen, the only time a new device may ask to pair.
    private(set) var pairingWindowOpen = false
    /// Mac / iPad (Build 32): Pair… was tapped for this nearby iPhone (its `CompanionNearbyPhone.id`) and no code,
    /// refusal or failure has come back yet. Its button shows "Connecting…" meanwhile and can't be tapped again.
    private(set) var pairingStartPhoneID: String?

    /// Stays the same for this receiver across launches; sent in hello so the iPhone knows it again.
    static var receiverID: String {
        let key = "companionReceiverID"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty { return saved }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }

    /// The hello a receiver sends (with its stable ID).
    static var receiverHello: CompanionWireMessage {
        .helloPeer(deviceName: localDeviceName, kind: currentDeviceKind, receiverID: receiverID)
    }

    @ObservationIgnored private weak var player: PlayerController?
    // User-initiated (utility until Build 30): it now opens every sealed audio chunk, and utility work is the
    // first to be slowed on a busy device (a 106 MB loopback transfer then took 9–11 s instead of under 1 s).
    @ObservationIgnored private let netQueue = DispatchQueue(label: "com.example.apexhiresplayer.companion", qos: .userInitiated)
    @ObservationIgnored private var started = false
    @ObservationIgnored private var appNapActivityToken: NSObjectProtocol?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var hasObservedInitialPath = false
    @ObservationIgnored private var lastPathSatisfied = false
    @ObservationIgnored private var lastPathInterfaceSignature: [String] = []
    @ObservationIgnored private var pathRestoredDebounceWork: DispatchWorkItem?

    nonisolated static let heartbeatTimeoutSeconds: Double = 30.0
    /// The id of the 5 s liveness pings. Their pongs only count as activity: sent while a file uploads, they wait
    /// behind it, and as clock samples they would push the good (quick) ones out.
    nonisolated static let livenessPingID = UUID(uuidString: "4C49564E-0000-4000-8000-000000000023")!
    private static let foregroundResumeTimeoutSeconds: Double = 15.0

    // iPhone publisher & multi-room coordinator state
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var listenerIsWaiting = false
    @ObservationIgnored private var listenerWaitingWatchdogWork: DispatchWorkItem?
    @ObservationIgnored private var listenerRestartWork: DispatchWorkItem?
    @ObservationIgnored private var peerConnections: [String: NWConnection] = [:]
    /// The secure channel of each trusted receiver in `peerConnections`.
    @ObservationIgnored private var peerChannels: [String: CompanionSecureChannel] = [:]
    /// Connections still in their handshake or pairing (not listed, nothing sent or taken), and old-app ones held.
    @ObservationIgnored private var pendingPeers: [String: PendingPeer] = [:]
    @ObservationIgnored private var readyPeerIDs: Set<String> = []
    @ObservationIgnored private var peerInfoByID: [String: CompanionPeerInfo] = [:]
    @ObservationIgnored private var peerLastActivityEpoch: [String: Double] = [:]
    @ObservationIgnored private var peerClockOffsets: [String: (offset: Double, bestRTT: Double)] = [:]
    @ObservationIgnored private var peerClockSamples: [String: [(offset: Double, rtt: Double)]] = [:]
    @ObservationIgnored private var peerPlaybackAnchors: [String: PeerPlaybackAnchor] = [:]
    @ObservationIgnored private var clockPingTimer: Timer?
    @ObservationIgnored private var cachedAssetTrackHash: String?
    @ObservationIgnored private var cachedArtJPEG: Data?
    @ObservationIgnored private var cachedLyricsPayload: CompanionLyricsPayload?
    @ObservationIgnored private var lastSentFullAssetHash: String?
    @ObservationIgnored private var assetLoadTask: Task<Void, Never>?
    @ObservationIgnored private var outgoingTransferTask: Task<Void, Never>?
    @ObservationIgnored private var joinTasksByPeerID: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var joiningPeersByStreamID: [UUID: JoiningStreamState] = [:]
    @ObservationIgnored private var activeJoinStreamIDs: Set<UUID> = []
    @ObservationIgnored private var skippedPeersByStreamID: [UUID: Set<String>] = [:]

    // Synchronized start barrier state
    @ObservationIgnored private var syncBarrier: CompanionSyncBarrier?
    @ObservationIgnored private var syncBarrierTask: Task<Void, Never>?
    /// Receivers of the main stream that were not ready at the synced start: each starts live when ready.
    @ObservationIgnored private var lateSyncPeerIDs: Set<String> = []
    /// Where the synced start put the song, for a late receiver before any receiver reported its position.
    @ObservationIgnored private var syncStartAnchor: (streamID: UUID, position: Double, senderEpoch: Double)?
    /// The stream each receiver has (main stream or its own join stream), sent with every synced start.
    @ObservationIgnored private var streamIDByPeerID: [String: UUID] = [:]

    // Build 23: rejoin of dropped receivers, single-receiver grace, streaming pings
    @ObservationIgnored private var rejoinBook = CompanionRejoinBook()
    @ObservationIgnored private var stableKeyByPeerID: [String: String] = [:]
    @ObservationIgnored private var singleGraceWork: DispatchWorkItem?
    @ObservationIgnored private let pingPump = CompanionPingPump()

    // Build 23 receiver: liveness probe, adopting a stream, a song end that the iPhone missed
    @ObservationIgnored private var probeWorkItems: [DispatchWorkItem] = []
    @ObservationIgnored private var probeSentEpoch: Double = 0
    @ObservationIgnored private var adoptedStreamID: UUID?
    @ObservationIgnored private var pendingFinishedStreamID: UUID?

    /// iPhone: waiting for the only receiver to come back (the phone stays silent meanwhile).
    var isAwaitingDroppedReceiver: Bool { singleGraceWork != nil }

    // Receiver (Mac / iPad) browser, reconnect watchdog & direct audio storage state
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var clientConnection: NWConnection?
    @ObservationIgnored private var clientChannel: CompanionSecureChannel?
    /// Ends a handshake or a pairing that takes too long.
    @ObservationIgnored private var clientHandshakeWork: DispatchWorkItem?
    /// The latest Bonjour results, to pair with one of them.
    @ObservationIgnored private var browseEndpoints: [String: NWEndpoint] = [:]
    /// iPhones that said they don't know this device (any more), or are an older app: not tried again by itself
    /// until the person taps Pair or Reconnect.
    @ObservationIgnored private var refusedPhoneFingerprints: Set<String> = []
    /// Tests (no Bonjour): the one iPhone refused this device, so it is not tried again by itself.
    @ObservationIgnored private var loopbackAutoConnectHeld = false
    @ObservationIgnored private var outdatedExpiryWork: DispatchWorkItem?
    /// Receiver: the connection now is a pairing the person started (not replaced by Bonjour results).
    @ObservationIgnored private var clientPairingMode = false
    /// Receiver: the name of the iPhone the person tapped Pair… for (for the status line and the notices).
    @ObservationIgnored private var clientPairingName = "iPhone"
    /// Ends the "Connecting…" of a Pair… tap after `pairingStartSeconds` at the latest.
    @ObservationIgnored private var pairingStartWork: DispatchWorkItem?
    @ObservationIgnored private var clientEndpoint: NWEndpoint?
    /// The paired iPhone chosen by itself, and its fingerprint: kept and cleared together (Build 32), so a
    /// reconnect to the same address checks that the same iPhone answers.
    @ObservationIgnored private var lastDiscoveredEndpoint: NWEndpoint? {
        didSet { if lastDiscoveredEndpoint == nil { lastDiscoveredFingerprint = nil } }
    }
    @ObservationIgnored private var lastDiscoveredFingerprint: String?
    @ObservationIgnored private var consecutiveFailedReconnects = 0
    @ObservationIgnored private var clientConnectionIsActive = false
    @ObservationIgnored private var lastServerActivityEpoch: Double = 0
    @ObservationIgnored private var receiverLivenessTimer: Timer?
    @ObservationIgnored private var browserRestartWork: DispatchWorkItem?
    @ObservationIgnored private var reconnectWork: DispatchWorkItem?
    @ObservationIgnored private var waitingWatchdogWork: DispatchWorkItem?
    /// Mac: the iPhone is in the browser's results right now.
    @ObservationIgnored private var bonjourPeerVisible = false
    /// Mac: a connection reached ready since the app opened (never reset while it runs).
    @ObservationIgnored private var connectedSinceLaunch = false
    /// The certain block came from the browser (no iPhone is seen then, so an empty result must not clear it).
    @ObservationIgnored private var localNetworkBlockedByBrowser = false
    /// Mac: when the client connection went into preparing, and the check that looks at it.
    @ObservationIgnored private var clientPreparingSince: Date?
    @ObservationIgnored private var localNetworkCheckWork: DispatchWorkItem?
    @ObservationIgnored private var orphanDirectPlaybackStopWork: DispatchWorkItem?
    @ObservationIgnored private var orphanDirectPlaybackStopToken = UUID()
    @ObservationIgnored private var cachedArtworkHash: String?
    /// The picture `remoteArtworkImage` was decoded from: a new cover for the same song has the same tag.
    @ObservationIgnored private var cachedArtworkData: Data?
    @ObservationIgnored private var incomingTransfer: IncomingDirectTransfer?
    /// Goes up with every new offer and every stop/abort, so a file that is still being closed on the I/O queue
    /// doesn't start playing over a newer track or after Stop.
    @ObservationIgnored private var incomingOfferGeneration = 0
    @ObservationIgnored private var directRemoteTrackHash: String?
    @ObservationIgnored private var cachedFilesByKey: [String: (fileName: String, fileSize: Int64)] = [:]
    @ObservationIgnored private var lastProgressReportTime: CFAbsoluteTime = 0

    private struct PeerPlaybackAnchor {
        let streamID: UUID
        let isPlaying: Bool
        let position: Double
        let senderEpoch: Double
    }

    private struct PendingPeer {
        let connection: NWConnection
        let channel: CompanionSecureChannel
        var timeout: DispatchWorkItem?
    }

    private struct JoiningStreamState {
        let peerID: String
        let startedEpoch: Double
        let anchorPosition: Double
        let isPlaying: Bool
    }

    nonisolated static func selectBestClockOffset(samples: [(offset: Double, rtt: Double)]) -> (offset: Double, bestRTT: Double)? {
        let valid = samples.filter { $0.rtt >= 0 }
        guard let best = valid.min(by: { $0.rtt < $1.rtt }) else { return nil }
        let cutoff = max(best.rtt * 1.15, best.rtt + 0.002)
        let cluster = valid.filter { $0.rtt <= cutoff }
        var weightSum = 0.0
        var weightedOffset = 0.0
        for sample in cluster {
            let w = 1.0 / max(0.0005, sample.rtt)
            weightSum += w
            weightedOffset += sample.offset * w
        }
        guard weightSum > 0 else { return (best.offset, best.rtt) }
        return (weightedOffset / weightSum, best.rtt)
    }

    nonisolated static func interpolatedJoinPosition(anchorPosition: Double, anchorSenderEpoch: Double, targetSenderEpoch: Double, duration: Double) -> Double {
        let raw = max(0, anchorPosition + max(0, targetSenderEpoch - anchorSenderEpoch))
        return duration > 0 ? min(raw, duration) : raw
    }

    nonisolated static func isHeartbeatTimedOut(lastActivityEpoch: Double, nowEpoch: Double, timeoutSeconds: Double) -> Bool {
        guard lastActivityEpoch > 0, timeoutSeconds > 0 else { return false }
        return (nowEpoch - lastActivityEpoch) > timeoutSeconds
    }

    nonisolated static func shouldPreserveDirectPlaybackOnDisconnect(isPlayingDirectRemote: Bool, isPlaying: Bool, stopRequestedExplicitly: Bool) -> Bool {
        isPlayingDirectRemote && isPlaying && !stopRequestedExplicitly
    }

    nonisolated static func shouldApplyPeerPlaybackState(
        peerID: String,
        primaryPeerID: String?,
        activePeerCount: Int,
        peerIsPlaying: Bool,
        otherActivePeerIsPlayingRecently: Bool
    ) -> Bool {
        if activePeerCount <= 1 { return true }
        if !peerIsPlaying && otherActivePeerIsPlayingRecently {
            return false
        }
        if peerID == primaryPeerID { return true }
        return peerIsPlaying
    }

    // MARK: Build 23 reconnect rules (pure, tested)

    /// One receiver alone dropped out: the iPhone waits this long for it before it gives up (and stays silent).
    nonisolated static let singleReceiverGraceSeconds: Double = 15
    /// A receiver that lost the iPhone plays its song to the end; this long after the end it stops if no iPhone is back.
    nonisolated static let orphanAfterSongEndSeconds: Double = 30
    /// Same song still playing on a returning receiver: off by less than this, it is left alone (no audible restart).
    nonisolated static let adoptToleranceSeconds: Double = 0.08
    /// Liveness probe: ask, then (for an older iPhone) say hello, then give up.
    nonisolated static let probeHelloAfterSeconds: Double = 2.5
    nonisolated static let probeGiveUpAfterSeconds: Double = 5.0
    /// The iPhone pings its receivers this often while it streams to them (off the main thread).
    nonisolated static let streamingPingIntervalSeconds: Double = 5.0
    /// kDNSServiceErr_PolicyDenied: macOS / iOS local network privacy said no.
    nonisolated static let dnsPolicyDeniedError: Int32 = -65570

    /// The receiver's own ID if it sent one (build 23+), else its kind and name.
    nonisolated static func receiverStableKey(receiverID: String?, name: String, kind: CompanionDeviceKind) -> String {
        if let receiverID, !receiverID.isEmpty { return "id:\(receiverID)" }
        return "name:\(kind.rawValue)|\(name)"
    }

    enum PeerDropAction: Equatable, Sendable {
        /// Not part of the group: nothing to remember.
        case forget
        /// Remember it for a rejoin; the others keep playing.
        case rememberKeepGroup
        /// It was the only receiver: remember it and wait the grace time before giving up.
        case rememberWithGrace
    }

    nonisolated static func peerDropAction(wasTargeted: Bool, remainingActiveCount: Int, isStreaming: Bool) -> PeerDropAction {
        guard wasTargeted, isStreaming else { return .forget }
        return remainingActiveCount == 0 ? .rememberWithGrace : .rememberKeepGroup
    }

    /// A start for a stream this receiver has not loaded is not for the song it plays. Older senders give no stream:
    /// then it is ignored only while a new file is still arriving.
    nonisolated static func shouldIgnoreStartSynced(streamID: UUID?, loadedStreamID: UUID?, isReceivingNewFile: Bool) -> Bool {
        if let streamID { return streamID != loadedStreamID }
        return isReceivingNewFile
    }

    /// A receiver that still plays the offered song keeps playing (it only takes the new stream's name).
    nonisolated static func receiverAdoptsOffer(
        isPlayingDirectRemote: Bool,
        isPlaying: Bool,
        localTrackHash: String?,
        offerTrackHash: String,
        hasCachedFile: Bool
    ) -> Bool {
        isPlayingDirectRemote && isPlaying && hasCachedFile && localTrackHash == offerTrackHash
    }

    /// Where the receiver will be at the start time, against where it should be.
    nonisolated static func needsResync(projectedPosition: Double, targetPosition: Double, tolerance: Double) -> Bool {
        abs(projectedPosition - targetPosition) > tolerance
    }

    /// Never replace a connection that is up and heard from within the heartbeat time.
    nonisolated static func shouldReplaceClientConnection(
        sameEndpoint: Bool,
        hasConnection: Bool,
        connectionIsActive: Bool,
        isConnected: Bool,
        lastActivityEpoch: Double,
        nowEpoch: Double,
        heartbeatSeconds: Double
    ) -> Bool {
        guard hasConnection else { return true }
        if sameEndpoint && connectionIsActive { return false }
        if isConnected && lastActivityEpoch > 0
            && !isHeartbeatTimedOut(lastActivityEpoch: lastActivityEpoch, nowEpoch: nowEpoch, timeoutSeconds: heartbeatSeconds) {
            return false
        }
        return true
    }

    nonisolated static func isLocalNetworkDenied(error: NWError?, unsatisfiedReason: NWPath.UnsatisfiedReason?) -> Bool {
        if unsatisfiedReason == .localNetworkDenied { return true }
        if case .dns(let code)? = error, code == dnsPolicyDeniedError { return true }
        return false
    }

    /// How sure the Mac is that local network privacy stops its connection to the iPhone.
    enum LocalNetworkBlock: Equatable, Sendable {
        case none
        /// Stuck connecting while Bonjour sees the iPhone: macOS may be blocking.
        case probably
        /// The system said so.
        case certain
    }

    /// A connection still preparing after this long, while Bonjour sees the iPhone, counts as "may be blocked".
    nonisolated static let localNetworkGuessAfterSeconds: Double = 8

    /// After a Mac install macOS can block the app with no error: the connection only stays in preparing.
    /// An iPhone that is closed or on another network leaves Bonjour; one that is asleep or refuses answers
    /// with waiting / failed. Neither is taken for a block. Once connected since the app opened, macOS allowed
    /// the local network, so a later stuck connect (iPhone asleep but still in Bonjour) is no guess; the system's own word still counts.
    nonisolated static func localNetworkBlock(
        connectionState: NWConnection.State,
        secondsPreparing: Double,
        peerVisibleInBonjour: Bool,
        unsatisfiedReason: NWPath.UnsatisfiedReason?,
        connectedSinceLaunch: Bool = false
    ) -> LocalNetworkBlock {
        let error: NWError?
        switch connectionState {
        case .ready:
            return .none
        case .waiting(let e), .failed(let e):
            error = e
        default:
            error = nil
        }
        if isLocalNetworkDenied(error: error, unsatisfiedReason: unsatisfiedReason) { return .certain }
        if connectionState == .preparing, peerVisibleInBonjour, !connectedSinceLaunch,
           secondsPreparing >= localNetworkGuessAfterSeconds {
            return .probably
        }
        return .none
    }

    /// Keep the Mac from idle sleep only while it plays as a receiver.
    nonisolated static func shouldHoldReceiverSleepGuard(isReceiver: Bool, isPlayingDirectRemote: Bool, isPlaying: Bool) -> Bool {
        isReceiver && isPlayingDirectRemote && isPlaying
    }

    /// Any data since the probe was sent counts as an answer.
    nonisolated static func probeWasAnswered(lastActivityEpoch: Double, probeSentEpoch: Double) -> Bool {
        lastActivityEpoch >= probeSentEpoch
    }

    /// Text for the line shown while macOS / iPadOS blocks the local network for the app.
    /// `certain` false: the Mac only guesses (stuck connecting), so the text says "may".
    nonisolated static func localNetworkBlockedText(isMac: Bool, certain: Bool = true) -> String {
        guard isMac else {
            return "iPadOS is blocking the local network for Apex Hi-Res Player. Open Settings > Privacy & Security > Local Network."
        }
        return "macOS \(certain ? "is" : "may be") blocking the local network for Apex Hi-Res Player. "
            + "In System Settings > Privacy & Security > Local Network, turn Apex Hi-Res Player off and on again, even if it is already on."
    }

    nonisolated static let usesPeerToPeerTransport = false

    nonisolated static func shouldCancelConnectionOnEmptyBrowseResults(hasActiveOrConnectingSocket: Bool) -> Bool {
        _ = hasActiveOrConnectingSocket
        return false
    }

    nonisolated static func hasMultiRoomBluetoothConflict(activePeerIDs: Set<String>, bluetoothPeerIDs: Set<String>) -> Bool {
        activePeerIDs.count > 1 && !activePeerIDs.isDisjoint(with: bluetoothPeerIDs)
    }

    nonisolated static func snapshotReconciliationAction(
        isPlayingDirectRemote: Bool,
        isReceivingDirectStream: Bool,
        localTrackHash: String?,
        localIsPlaying: Bool,
        snapshotTrackHash: String,
        snapshotIsDirectStream: Bool,
        snapshotIsPlaying: Bool
    ) -> SnapshotReconciliationAction {
        guard isPlayingDirectRemote, !isReceivingDirectStream else { return .none }
        if !snapshotIsDirectStream { return .stopLocal }
        if localTrackHash == snapshotTrackHash, !snapshotIsPlaying, localIsPlaying { return .pauseLocal }
        return .none
    }

    nonisolated static func shouldMutateRemoteSnapshot(
        previous: CompanionNowPlayingSnapshot?,
        next: CompanionNowPlayingSnapshot,
        at nowEpoch: Double
    ) -> Bool {
        guard let previous else { return true }
        if previous.deviceName != next.deviceName
            || previous.trackHash != next.trackHash
            || previous.title != next.title
            || previous.artist != next.artist
            || previous.album != next.album
            || previous.qualityLabel != next.qualityLabel
            || previous.formatDetail != next.formatDetail
            || previous.routeSummary != next.routeSummary
            || previous.isPlaying != next.isPlaying
            || previous.duration != next.duration
            || previous.shuffle != next.shuffle
            || previous.repeatMode != next.repeatMode
            || previous.isDirectHiResStream != next.isDirectHiResStream
            || previous.activeDirectReceiverName != next.activeDirectReceiverName
            || previous.isBitPerfect != next.isBitPerfect
            || (previous.artworkJPEG != nil) != (next.artworkJPEG != nil)
            || previous.artworkJPEG != next.artworkJPEG
            || (previous.lyrics != nil) != (next.lyrics != nil) {
            return true
        }
        return abs(previous.interpolatedPosition(at: nowEpoch) - next.anchorPosition) > 0.75
    }

    private nonisolated static func makeTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = Self.usesPeerToPeerTransport
        return params
    }

    private struct IncomingDirectTransfer {
        let offer: CompanionDirectTrackOffer
        let fileName: String
        let fileURL: URL
        let handle: FileHandle
        var bytesWritten: Int64 = 0
    }

    private init() {
        loopback = nil
        trustStore = .shared
        pairedDevices = trustStore.trustedDevices
    }

    /// This device's identity and paired devices (the app's own, or a test's).
    @ObservationIgnored let trustStore: CompanionTrustStore

    /// Tests only: another service in the same process, with its own role, name and receiver ID, that finds its
    /// peer at a loopback address instead of by Bonjour. The app only uses `shared`, which never has this.
    struct LoopbackSetup {
        var isReceiver: Bool
        var deviceName: String
        var kind: CompanionDeviceKind = .mac
        var receiverID: String?
        /// Receiver: where the sender listens.
        var senderEndpoint: NWEndpoint?
        /// The files this instance writes in the shared cache folder start with this.
        var cacheFilePrefix: String = ""
        /// Its own identity and paired devices, in a test folder.
        var trustStore: CompanionTrustStore?
    }

    @ObservationIgnored private let loopback: LoopbackSetup?
    /// Tests: the sender's loopback port once it listens.
    @ObservationIgnored private(set) var loopbackListenPort: UInt16?

    init(loopback: LoopbackSetup) {
        self.loopback = loopback
        trustStore = loopback.trustStore ?? CompanionTrustStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("hrc-test-\(UUID().uuidString)", isDirectory: true))
        pairedDevices = trustStore.trustedDevices
    }

    private var isReceiverRole: Bool { loopback?.isReceiver ?? Self.isReceiverDevice }
    private var myName: String { loopback?.deviceName ?? Self.localDeviceName }
    private var myKind: CompanionDeviceKind { loopback?.kind ?? Self.currentDeviceKind }
    private var myReceiverID: String? {
        guard isReceiverRole else { return nil }
        return loopback != nil ? loopback?.receiverID : Self.receiverID
    }
    private var myHello: CompanionWireMessage {
        guard let loopback else { return Self.receiverHello }
        return .helloPeer(deviceName: loopback.deviceName, kind: loopback.kind, receiverID: loopback.receiverID)
    }
    private var cacheFilePrefix: String { loopback?.cacheFilePrefix ?? "" }

    /// Tests: start without the network path monitor, the app-nap token or Bonjour.
    func startLoopback(player: PlayerController) {
        self.player = player
        guard !started, loopback != nil else { return }
        started = true
        if isReceiverRole {
            startMacBrowser()
        } else {
            startPhonePublisher()
        }
    }

    /// Tests: close every connection and stop listening.
    func stopLoopback() {
        guard loopback != nil else { return }
        started = false
        reconnectWork?.cancel()
        browserRestartWork?.cancel()
        waitingWatchdogWork?.cancel()
        receiverLivenessTimer?.invalidate()
        receiverLivenessTimer = nil
        clientHandshakeWork?.cancel()
        clientChannel?.close()
        clientConnection?.cancel()
        clientConnection = nil
        clientChannel = nil
        listener?.cancel()
        listener = nil
        for conn in peerConnections.values { conn.cancel() }
        for pending in pendingPeers.values {
            pending.timeout?.cancel()
            pending.channel.close()
            pending.connection.cancel()
        }
        pendingPeers.removeAll()
        pairingPrompt = nil
        endPairingStart()
        pingPump.setTargets([], interval: Self.streamingPingIntervalSeconds)
        cancelSingleReceiverGrace()
    }

    func start(player: PlayerController) {
        self.player = player
        guard !started else { return }
        started = true
        #if targetEnvironment(macCatalyst)
        if appNapActivityToken == nil {
            appNapActivityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Hi-Res Connect Receiver"
            )
        }
        #endif
        startNetworkPathMonitor()
        if self.isReceiverRole {
            refreshReceiverStatus()
            startMacBrowser()
        } else {
            connectionStatusText = Self.phoneReadyText
            startPhonePublisher()
        }
    }

    func handleAppBecameActive() {
        guard started else { return }
        if self.isReceiverRole {
            if isConnectedToPeer {
                let now = Date().timeIntervalSince1970
                if Self.isHeartbeatTimedOut(
                    lastActivityEpoch: lastServerActivityEpoch,
                    nowEpoch: now,
                    timeoutSeconds: Self.foregroundResumeTimeoutSeconds
                ) {
                    // Quiet for a while is not dead: ask first, reconnect only if nothing comes back.
                    probeConnectionThenReconnect(reason: "app became active")
                } else {
                    sendToMacPeer(self.myHello)
                    sendReceiverRouteInfo()
                }
            } else if !clientConnectionIsActive {
                reconnectNow()
            }
        } else {
            if listener == nil || listenerIsWaiting {
                startPhonePublisher()
            }
            sendClockPingsToAllPeers()
            if let player {
                broadcastCurrentState(from: player)
            }
        }
    }

    /// Receiver: a quiet connection gets a small ping (a build 23 iPhone answers with a pong), then a hello (every
    /// iPhone answers that with its now-playing state). Only if nothing at all arrives within 5 s, reconnect.
    private func probeConnectionThenReconnect(reason: String) {
        guard self.isReceiverRole, isConnectedToPeer, clientConnection != nil else {
            reconnectNow()
            return
        }
        guard probeWorkItems.isEmpty else { return }
        let sent = Date().timeIntervalSince1970
        probeSentEpoch = sent
        companionConnectLog.info("probe: \(reason, privacy: .public), quiet for \(Int(sent - self.lastServerActivityEpoch), privacy: .public) s")
        sendToMacPeer(.clockPing(id: UUID(), senderEpoch: sent))
        let hello = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isConnectedToPeer,
                      !Self.probeWasAnswered(lastActivityEpoch: self.lastServerActivityEpoch, probeSentEpoch: sent) else { return }
                self.sendToMacPeer(self.myHello)
            }
        }
        let giveUp = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.probeWorkItems.removeAll()
                guard self.isConnectedToPeer else { return }
                if Self.probeWasAnswered(lastActivityEpoch: self.lastServerActivityEpoch, probeSentEpoch: sent) {
                    companionConnectLog.info("probe answered: connection kept")
                } else {
                    companionConnectLog.notice("timeout: no answer to probe within \(Int(Self.probeGiveUpAfterSeconds), privacy: .public) s, reconnecting")
                    self.reconnectNow()
                }
            }
        }
        probeWorkItems = [hello, giveUp]
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.probeHelloAfterSeconds, execute: hello)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.probeGiveUpAfterSeconds, execute: giveUp)
    }

    private func cancelProbe() {
        for item in probeWorkItems { item.cancel() }
        probeWorkItems.removeAll()
    }

    func reconnectNow() {
        if self.isReceiverRole {
            cancelProbe()
            browserRestartWork?.cancel()
            reconnectWork?.cancel()
            waitingWatchdogWork?.cancel()
            cancelOrphanDirectPlaybackStopTimer()
            clientHandshakeWork?.cancel()
            clientChannel?.close()
            clientChannel = nil
            clientConnection?.cancel()
            clientConnection = nil
            clientPairingMode = false
            endPairingStart()
            if pairingPrompt?.connectionID == "iphone" { pairingPrompt = nil }
            stopLocalNetworkCheck()
            bonjourPeerVisible = false
            clientEndpoint = nil
            lastDiscoveredEndpoint = nil
            consecutiveFailedReconnects = 0
            clientConnectionIsActive = false
            resetMacClientState()
            browser?.cancel()
            browser = nil
            refreshReceiverStatus()
            startMacBrowser()
        } else {
            if listener == nil || listenerIsWaiting || peerConnections.isEmpty {
                startPhonePublisher()
            }
            sendClockPingsToAllPeers()
            if let player {
                broadcastCurrentState(from: player)
            }
        }
    }

    // MARK: - Network Path Monitor (Wake / Wi-Fi Transition Recovery)

    private func startNetworkPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            let signature = path.availableInterfaces.map { "\($0.name)#\($0.index)" }
            Task { @MainActor [weak self] in
                self?.handlePathUpdate(status: status, interfaceSignature: signature)
            }
        }
        monitor.start(queue: netQueue)
        pathMonitor = monitor
    }

    private func handlePathUpdate(status: NWPath.Status, interfaceSignature: [String]) {
        let isSatisfied = (status == .satisfied)
        if !hasObservedInitialPath {
            hasObservedInitialPath = true
            lastPathSatisfied = isSatisfied
            lastPathInterfaceSignature = interfaceSignature
            return
        }

        let transitionedToSatisfied = isSatisfied && !lastPathSatisfied
        let interfacesChanged = isSatisfied && (interfaceSignature != lastPathInterfaceSignature)

        lastPathSatisfied = isSatisfied
        lastPathInterfaceSignature = interfaceSignature

        if !isSatisfied {
            pathRestoredDebounceWork?.cancel()
            pathRestoredDebounceWork = nil
            return
        }

        if transitionedToSatisfied || interfacesChanged {
            scheduleNetworkPathRestored()
        }
    }

    private func scheduleNetworkPathRestored() {
        pathRestoredDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.started, self.lastPathSatisfied else { return }
                self.pathRestoredDebounceWork = nil
                self.handleNetworkPathRestored()
            }
        }
        pathRestoredDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func handleNetworkPathRestored() {
        guard started else { return }
        if self.isReceiverRole {
            let now = Date().timeIntervalSince1970
            let heartbeatStale = isConnectedToPeer && Self.isHeartbeatTimedOut(
                lastActivityEpoch: lastServerActivityEpoch,
                nowEpoch: now,
                timeoutSeconds: Self.foregroundResumeTimeoutSeconds
            )
            if !isConnectedToPeer {
                reconnectNow()
            } else if heartbeatStale {
                probeConnectionThenReconnect(reason: "network path changed")
            } else {
                sendToMacPeer(self.myHello)
                sendReceiverRouteInfo()
            }
        } else {
            if listener == nil || listenerIsWaiting {
                startPhonePublisher()
            }
            sendClockPingsToAllPeers()
            if let player {
                broadcastCurrentState(from: player)
            }
        }
    }

    func requestExpandMirror() {
        requestMirrorOpenToken += 1
    }

    // MARK: - Build 31: pairing (only ever started by the person)

    /// Refresh or Reconnect tapped: iPhones that turned this device away are tried again too.
    func reconnectFromUser() {
        refusedPhoneFingerprints.removeAll()
        loopbackAutoConnectHeld = false
        pairingNotice = nil
        reconnectNow()
    }

    /// iPhone: Hi-Res Connect is on screen (a new Mac or iPad may ask to pair) or not any more.
    func setPairingWindowOpen(_ open: Bool) {
        guard !isReceiverRole, pairingWindowOpen != open else { return }
        pairingWindowOpen = open
        if !open {
            if let prompt = pairingPrompt {
                pendingPeers[prompt.connectionID]?.channel.declinePairing()
                dropPending(prompt.connectionID, after: 0.3)
                pairingPrompt = nil
            }
            pairingNotice = nil
        }
    }

    /// What a Pair… tap did (Build 32: never nothing without a word).
    enum PairTapResult: Equatable, Sendable {
        /// The connection to the iPhone starts; its button shows "Connecting…".
        case started
        /// A pairing is going on already (a second tap, or a code on screen): nothing changes.
        case alreadyPairing
        /// The iPhone's address isn't known (any more): a notice says so and Bonjour looks again.
        case notFound
        /// Not a Mac or iPad.
        case notReceiver
    }

    /// The longest a Pair… tap shows "Connecting…" before the code, a refusal or a failure.
    nonisolated static let pairingStartSeconds: Double = 10

    /// Mac / iPad: Pair… tapped for an iPhone it doesn't know.
    @discardableResult
    func pair(withPhone phoneID: String) -> PairTapResult {
        guard isReceiverRole else { return .notReceiver }
        let phone = nearbyPhones.first { $0.id == phoneID }
        let shortFingerprint = phone?.fingerprint.map { String($0.prefix(8)) } ?? "none"
        guard pairingPrompt == nil, pairingStartPhoneID == nil else {
            companionConnectLog.notice("pairing: Pair… tap for \(shortFingerprint, privacy: .public) ignored, a pairing is going on")
            return .alreadyPairing
        }
        let endpoint: NWEndpoint? = browseEndpoints[phoneID] ?? (loopback?.senderEndpoint.flatMap { phoneID == "loopback" ? $0 : nil })
        let name = phone?.name ?? "The iPhone"
        guard let endpoint else {
            companionConnectLog.notice("pairing: Pair… tap for \(shortFingerprint, privacy: .public) without a known address, looking again")
            pairingNotice = Self.pairingNotFoundText(phoneName: name)
            restartBrowserAfterLostPhone()
            return .notFound
        }
        companionConnectLog.notice("pairing: Pair… tapped for \(shortFingerprint, privacy: .public)")
        if let fingerprint = phone?.fingerprint {
            refusedPhoneFingerprints.remove(fingerprint)
        }
        loopbackAutoConnectHeld = false
        pairingNotice = nil
        resetMacClientState()
        clientPairingName = phone?.name ?? "iPhone"
        beginPairingStart(phoneID: phoneID, shortFingerprint: shortFingerprint)
        connectToDiscoveredEndpoint(endpoint, mode: .pair)
        return .started
    }

    /// The Pair… button turns into "Connecting…" until the code, a refusal, a failure or the time limit.
    private func beginPairingStart(phoneID: String, shortFingerprint: String) {
        pairingStartWork?.cancel()
        pairingStartPhoneID = phoneID
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pairingStartPhoneID == phoneID, self.pairingPrompt == nil else { return }
                companionConnectLog.notice("pairing: connect time-out after \(Int(Self.pairingStartSeconds), privacy: .public) s for \(shortFingerprint, privacy: .public)")
                self.pairingNotice = Self.pairingNoAnswerText(phoneName: self.clientPairingName)
                self.endPairingStart()
                if self.clientPairingMode, self.clientChannel?.isEstablished != true {
                    self.clientConnection?.cancel()
                }
            }
        }
        pairingStartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pairingStartSeconds, execute: work)
    }

    /// The Pair… tap has its answer (or none is coming): the button shows Pair… again.
    private func endPairingStart() {
        pairingStartWork?.cancel()
        pairingStartWork = nil
        if pairingStartPhoneID != nil { pairingStartPhoneID = nil }
    }

    /// A Pair… tap found no address: Bonjour starts over, so the list is fresh again in a moment.
    private func restartBrowserAfterLostPhone() {
        guard loopback == nil, started else { return }
        browserRestartWork?.cancel()
        browserRestartWork = nil
        browser?.cancel()
        browser = nil
        startMacBrowser()
    }

    nonisolated static func pairingNotFoundText(phoneName: String) -> String {
        "\(phoneName) isn't reachable right now. Hi-Res Connect is looking for it again; tap Pair… in a moment."
    }

    nonisolated static func pairingNoAnswerText(phoneName: String) -> String {
        "\(phoneName) didn't answer. Keep Hi-Res Connect open on the iPhone and try again."
    }

    /// Pair tapped by this person (the code is the same on both screens).
    func confirmPairing() {
        guard var prompt = pairingPrompt, !prompt.localConfirmed else { return }
        let channel = isReceiverRole ? clientChannel : pendingPeers[prompt.connectionID]?.channel
        guard let channel else { return }
        prompt.localConfirmed = true
        pairingPrompt = prompt
        guard let identity = channel.confirmPairing() else { return }
        // The other person had confirmed already: trusted now.
        if isReceiverRole {
            if let conn = clientConnection { handleReceiverChannelEvent(.established(identity, newlyPaired: true), conn: conn) }
        } else {
            handlePhoneChannelEvent(.established(identity, newlyPaired: true), peerID: prompt.connectionID)
        }
    }

    /// Don't Pair tapped: nothing is trusted, and the other side is told.
    func declinePairing() {
        guard let prompt = pairingPrompt else { return }
        pairingPrompt = nil
        pairingNotice = nil
        if isReceiverRole {
            clientChannel?.declinePairing()
            if let conn = clientConnection {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { conn.cancel() }
            }
            if let fingerprint = clientChannel?.peerIdentity?.fingerprint { refusedPhoneFingerprints.insert(fingerprint) }
            if loopback != nil { loopbackAutoConnectHeld = true }
        } else {
            pendingPeers[prompt.connectionID]?.channel.declinePairing()
            dropPending(prompt.connectionID, after: 0.3)
        }
    }

    /// Options > Paired Devices > Remove: forgotten, and its connection (if any) ends at once.
    func removePairedDevice(_ fingerprint: String) {
        trustStore.remove(fingerprint: fingerprint)
        pairedDevices = trustStore.trustedDevices
        companionConnectLog.notice("pairing: removed \(fingerprint.prefix(8), privacy: .public)")
        if isReceiverRole {
            if clientChannel?.peerIdentity?.fingerprint == fingerprint {
                if player?.isPlayingDirectRemote == true {
                    directRemoteTrackHash = nil
                    player?.stopDirectRemotePlayback()
                    BackgroundStandbyAudio.shared.setRemoteReceivingSessionActive(false)
                }
                reconnectNow()
            }
            nearbyPhones = nearbyPhones.map { phone in
                var p = phone
                if p.fingerprint == fingerprint { p.isPaired = false }
                return p
            }
        } else {
            for (pid, channel) in peerChannels where channel.peerIdentity?.fingerprint == fingerprint {
                if activeDirectPeerIDs.contains(pid) {
                    // Out of the group for good (never put back), and the device is told to stop.
                    let stoppedAll = stopDirectStreamOnMac(onlyPeerID: pid)
                    if stoppedAll { player?.handleDirectPeerDisconnected() }
                }
                if let key = stableKeyByPeerID[pid] { rejoinBook.forget(key) }
                if let conn = peerConnections[pid] {
                    channel.close()
                    handlePeerDisconnected(peerID: pid, expectedConnection: conn, reason: "removed from paired devices")
                    conn.cancel()
                }
            }
        }
    }

    func notifyMacSwitchedToLocal() {
        cancelOrphanDirectPlaybackStopTimer()
        directRemoteTrackHash = nil
        BackgroundStandbyAudio.shared.setRemoteReceivingSessionActive(false)
        sendRemoteCommand(.macSwitchedToLocal)
    }

    func sendReceiverRouteInfo() {
        guard self.isReceiverRole, isConnectedToPeer, clientConnection != nil else { return }
        sendToMacPeer(.peerRouteInfo(
            routeName: AudioSessionManager.routeName,
            isBluetooth: AudioSessionManager.isBluetoothOutput
        ))
    }

    func toggleDirectTargetPeer(_ peerID: String) {
        guard !self.isReceiverRole, let player else { return }
        if player.isDirectMacOutput {
            if activeDirectPeerIDs.contains(peerID) {
                player.leavePeerFromDirectOutput(peerID)
            } else {
                var updated = activeDirectPeerIDs
                updated.insert(peerID)
                player.setDirectTargets(updated)
            }
        } else {
            player.setDirectTargets([peerID])
        }
    }

    // MARK: - iPhone Publisher -> Mac / iPad Receivers

    func broadcastCurrentState(from player: PlayerController) {
        guard !self.isReceiverRole else { return }
        guard let track = player.current?.track else {
            lastSentFullAssetHash = nil
            sendToAllPeers(.clearNowPlaying)
            return
        }
        guard !peerConnections.isEmpty else { return }

        // The song's identity stays the same when its cover changes (a cover added in the app), so a Mac or iPad
        // keeps playing and keeps its closed mirror closed; the new picture still goes out (assetHash).
        let hash = Self.trackHash(for: track)
        let assetHash = "\(hash)|\(track.artworkKey ?? "")"
        let activeName = player.isDirectMacOutput ? activeDirectSummaryName : nil
        let targetDisplay = activeName ?? "Receiver"
        let routeText: String
        let summary: String
        let bitPerfectNow: Bool
        if player.isDirectMacOutput {
            if activeDirectPeerIDs.count > 1 {
                let prefix = "Synced · \(activeDirectPeerIDs.count) Devices"
                routeText = player.directMacRouteSummary.isEmpty ? prefix : "\(prefix) · \(player.directMacRouteSummary)"
            } else {
                routeText = player.directMacRouteSummary.isEmpty ? "Hi-Res Direct → \(targetDisplay)" : player.directMacRouteSummary
            }
            summary = isTransferringToMac
                ? "Sending lossless stream to \(targetDisplay)…"
                : routeText
            bitPerfectNow = player.directMacIsBitPerfect
        } else {
            routeText = AudioSessionManager.routeName
            summary = player.status.summary.isEmpty ? routeText : "\(routeText) · \(player.status.summary)"
            bitPerfectNow = player.status.isBitPerfect || player.status.isDoP
        }

        let sendSnapshot: (Data?, CompanionLyricsPayload?, Bool) -> Void = { [weak self] artData, lyricsPayload, markFull in
            guard let self else { return }
            let snap = CompanionNowPlayingSnapshot(
                deviceName: self.myName,
                trackHash: hash,
                title: track.displayTitle,
                artist: track.displayArtist,
                album: track.displayAlbum,
                qualityLabel: track.qualityLabel,
                formatDetail: track.formatDetail,
                routeSummary: summary,
                isPlaying: player.isPlaying,
                duration: player.duration,
                anchorPosition: player.position,
                anchorTimestamp: Date().timeIntervalSince1970,
                shuffle: player.settings.shuffle,
                repeatMode: player.settings.repeatMode,
                isDirectHiResStream: player.isDirectMacOutput,
                activeDirectReceiverName: activeName,
                isBitPerfect: bitPerfectNow,
                artworkJPEG: artData,
                lyrics: lyricsPayload,
                isMultiRoomSynced: player.isDirectMacOutput && activeDirectPeerIDs.count > 1
            )
            if markFull {
                self.lastSentFullAssetHash = assetHash
            }
            self.sendToAllPeers(.snapshot(snap))
        }

        if cachedAssetTrackHash == assetHash {
            if lastSentFullAssetHash == assetHash {
                sendSnapshot(nil, nil, false)
            } else {
                sendSnapshot(cachedArtJPEG, cachedLyricsPayload, true)
            }
            return
        }

        sendSnapshot(nil, nil, false)
        assetLoadTask?.cancel()
        let fetchOnline = player.settings.fetchLyricsOnline
        let syncedOnly = player.settings.syncedLyricsOnly
        assetLoadTask = Task.detached(priority: .utility) {
            let img = track.artworkKey.flatMap { ArtworkStore.shared.image(for: $0, maxPixels: 800) }
            let jpeg = img?.jpegData(compressionQuality: 0.80)

            var foundLyrics = LyricsLoader.loadPasted(for: track)
                ?? LyricsLoader.loadPicked(for: track)
                ?? LyricsLoader.load(for: track)
            if foundLyrics == nil && fetchOnline {
                foundLyrics = await LyricsLoader.loadOnline(for: track, syncedOnly: syncedOnly)
            }
            let lyricsPayload = foundLyrics.map { CompanionLyricsPayload(lyrics: $0) }
            if Task.isCancelled { return }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.cachedAssetTrackHash = assetHash
                self.cachedArtJPEG = jpeg
                self.cachedLyricsPayload = lyricsPayload
                if self.player?.current?.track.relativePath == track.relativePath {
                    sendSnapshot(jpeg, lyricsPayload, true)
                }
            }
        }
    }

    // MARK: - Hi-Res Connect Outgoing Multi-Room Stream (iPhone -> Mac / iPad)

    func startDirectStream(track: Track, startPosition: Double, paused: Bool, targetPeerIDs: Set<String>? = nil) {
        guard !self.isReceiverRole else { return }

        let desiredTargets: Set<String>
        if let explicit = targetPeerIDs {
            // The user picked the group: receivers that dropped out of the old group are not put back.
            desiredTargets = explicit
            forgetDroppedReceivers()
        } else if !activeDirectPeerIDs.isEmpty {
            desiredTargets = activeDirectPeerIDs
        } else if isAwaitingDroppedReceiver {
            // The only receiver is reconnecting: it gets this song when it is back.
            desiredTargets = []
        } else if let firstID = connectedReceivers.first?.id {
            desiredTargets = [firstID]
        } else {
            desiredTargets = []
        }

        let validTargets = Set(desiredTargets.filter { peerConnections[$0] != nil })
        guard !validTargets.isEmpty else {
            cancelAllDirectTransfers(notifyRemoteStop: false)
            activeDirectPeerIDs.removeAll()
            if isAwaitingDroppedReceiver && targetPeerIDs == nil {
                refreshPingPump()
                return
            }
            player?.handleDirectPeerDisconnected()
            refreshPingPump()
            return
        }
        cancelSingleReceiverGrace()

        let removedTargets = activeDirectPeerIDs.subtracting(validTargets)
        for pid in removedTargets {
            joinTasksByPeerID[pid]?.cancel()
            joinTasksByPeerID.removeValue(forKey: pid)
            send(.directControl(.stop), to: pid)
            markPeerStoppedInLiveStatus(pid)
        }

        cancelAllDirectTransfers(notifyRemoteStop: false)
        activeDirectPeerIDs = validTargets
        connectedPeerName = activeDirectSummaryName

        let streamID = UUID()
        activeOutgoingStreamID = streamID
        skippedPeersByStreamID[streamID] = []

        for pid in validTargets { streamIDByPeerID[pid] = streamID }

        let useSyncedStart = (validTargets.count > 1) && !paused
        syncBarrier = useSyncedStart ? CompanionSyncBarrier(streamID: streamID, targets: validTargets, position: startPosition) : nil
        lateSyncPeerIDs = []
        syncStartAnchor = nil

        let offer = buildOffer(streamID: streamID, track: track, startPosition: startPosition, paused: paused, waitForSyncStart: useSyncedStart)
        let summaryLabel = activeDirectSummaryName

        isTransferringToMac = true
        directTransferProgress = 0
        directTransferLabel = "Streaming \(track.formatShortName)…"

        let streamTargets: [StreamTarget] = validTargets.sorted().compactMap { pid in
            guard let conn = peerConnections[pid], let channel = peerChannels[pid] else { return nil }
            return StreamTarget(peerID: pid, connection: conn, channel: channel)
        }
        for target in streamTargets {
            send(.directStreamStart(offer), to: target.peerID)
        }

        if useSyncedStart {
            triggerClockBurst(for: validTargets)
            // Not a fixed time from the offer: a big file on slow Wi-Fi may take minutes on one receiver. Start the
            // ready ones once all are ready, or 10 s after the first one was; the others start live when they are.
            syncBarrierTask?.cancel()
            syncBarrierTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self, let barrier = self.syncBarrier, barrier.streamID == streamID else { return }
                    if barrier.shouldFire(now: Date().timeIntervalSince1970) {
                        self.firePendingSyncStart()
                        return
                    }
                }
            }
        }
        refreshPingPump()

        let sourceURL = track.url
        let actualSize = offer.fileSize
        let bgBox = BackgroundTaskTokenBox()

        outgoingTransferTask = Task.detached(priority: .userInitiated) { [weak self] in
            #if !targetEnvironment(macCatalyst)
            let token = await MainActor.run {
                UIApplication.shared.beginBackgroundTask(withName: "HiResDirectTransfer") {
                    if bgBox.id != .invalid {
                        UIApplication.shared.endBackgroundTask(bgBox.id)
                        bgBox.id = .invalid
                    }
                }
            }
            bgBox.id = token
            #endif
            defer {
                #if !targetEnvironment(macCatalyst)
                Task { @MainActor in
                    if bgBox.id != .invalid {
                        UIApplication.shared.endBackgroundTask(bgBox.id)
                        bgBox.id = .invalid
                    }
                }
                #endif
            }

            do {
                let handle = try FileHandle(forReadingFrom: sourceURL)
                defer { try? handle.close() }

                let chunkSize = 262_144
                var sentBytes: Int64 = 0
                var lastReport: CFAbsoluteTime = 0

                while !Task.isCancelled {
                    let skippedSet = await MainActor.run { [weak self] in
                        self?.skippedPeersByStreamID[streamID] ?? []
                    }
                    let remainingTargets = streamTargets.filter { !skippedSet.contains($0.peerID) }
                    if remainingTargets.isEmpty {
                        await MainActor.run { [weak self] in
                            guard let self, self.activeOutgoingStreamID == streamID else { return }
                            self.isTransferringToMac = false
                            self.directTransferProgress = 1.0
                            self.directTransferLabel = ""
                        }
                        return
                    }

                    let chunk = try handle.read(upToCount: chunkSize) ?? Data()
                    if chunk.isEmpty { break }

                    let body = CompanionWireMessage.audioChunkBody(streamID: streamID, data: chunk)
                    await withTaskGroup(of: Void.self) { group in
                        for target in remainingTargets {
                            group.addTask {
                                await Self.sendFrameWithBackpressure(body, on: target)
                            }
                        }
                    }

                    sentBytes += Int64(chunk.count)
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastReport >= 0.10 || sentBytes >= actualSize {
                        lastReport = now
                        let ratio = actualSize > 0 ? min(1.0, Double(sentBytes) / Double(actualSize)) : 0.5
                        let progressedPeers = remainingTargets.map(\.peerID)
                        await MainActor.run { [weak self] in
                            guard let self, self.activeOutgoingStreamID == streamID else { return }
                            self.directTransferProgress = ratio
                            // A receiver busy writing a big file may answer pings late: data it takes counts as alive.
                            self.markUploadProgress(for: progressedPeers)
                        }
                    }
                }

                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.activeOutgoingStreamID == streamID else { return }
                    let skippedSet = self.skippedPeersByStreamID[streamID] ?? []
                    for target in streamTargets where !skippedSet.contains(target.peerID) {
                        self.send(.directStreamEnd(streamID), to: target.peerID)
                    }
                    self.isTransferringToMac = false
                    self.directTransferProgress = 1.0
                    self.directTransferLabel = ""
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.activeOutgoingStreamID == streamID else { return }
                    for target in streamTargets {
                        self.send(.directStreamAbort(streamID), to: target.peerID)
                    }
                    self.isTransferringToMac = false
                    self.directTransferProgress = 0
                    self.directTransferLabel = ""
                    self.player?.errorMessage = "Couldn't stream \(track.displayTitle) to \(summaryLabel): \(error.localizedDescription)"
                    self.player?.setDirectMacOutput(false, targetPeerID: nil)
                }
            }
        }
    }

    /// Streams a track only to a late-joining peer (e.g. adding iPad mid-song while Mac keeps playing uninterrupted).
    func joinPeerToActiveDirectStream(peerID: String, track: Track, livePosition: Double, isPlaying: Bool) {
        guard !self.isReceiverRole, let targetConn = peerConnections[peerID], let targetChannel = peerChannels[peerID] else { return }
        let joinTarget = StreamTarget(peerID: peerID, connection: targetConn, channel: targetChannel)

        joinTasksByPeerID[peerID]?.cancel()
        activeDirectPeerIDs.insert(peerID)
        connectedPeerName = activeDirectSummaryName

        cancelSingleReceiverGrace()
        let joinStreamID = UUID()
        streamIDByPeerID[peerID] = joinStreamID
        activeJoinStreamIDs.insert(joinStreamID)
        skippedPeersByStreamID[joinStreamID] = []
        joiningPeersByStreamID[joinStreamID] = JoiningStreamState(
            peerID: peerID,
            startedEpoch: Date().timeIntervalSince1970,
            anchorPosition: livePosition,
            isPlaying: isPlaying
        )

        let offer = buildOffer(streamID: joinStreamID, track: track, startPosition: livePosition, paused: !isPlaying, waitForSyncStart: isPlaying)
        let targetName = peerInfoByID[peerID]?.name ?? "Device"
        let sourceURL = track.url
        let bgBox = BackgroundTaskTokenBox()

        isTransferringToMac = true
        directTransferProgress = 0
        directTransferLabel = "Syncing \(targetName)…"
        triggerClockBurst(for: [peerID])
        send(.directStreamStart(offer), to: peerID)
        refreshPingPump()

        joinTasksByPeerID[peerID] = Task.detached(priority: .userInitiated) { [weak self] in
            #if !targetEnvironment(macCatalyst)
            let token = await MainActor.run {
                UIApplication.shared.beginBackgroundTask(withName: "HiResDirectJoinTransfer") {
                    if bgBox.id != .invalid {
                        UIApplication.shared.endBackgroundTask(bgBox.id)
                        bgBox.id = .invalid
                    }
                }
            }
            bgBox.id = token
            #endif
            defer {
                #if !targetEnvironment(macCatalyst)
                Task { @MainActor in
                    if bgBox.id != .invalid {
                        UIApplication.shared.endBackgroundTask(bgBox.id)
                        bgBox.id = .invalid
                    }
                }
                #endif
            }

            do {
                let handle = try FileHandle(forReadingFrom: sourceURL)
                defer { try? handle.close() }
                let chunkSize = 262_144
                var sentBytes: Int64 = 0
                var lastReport: CFAbsoluteTime = 0

                while !Task.isCancelled {
                    let shouldSkip = await MainActor.run { [weak self] in
                        self?.skippedPeersByStreamID[joinStreamID]?.contains(peerID) ?? false
                    }
                    if shouldSkip {
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            self.isTransferringToMac = false
                            self.directTransferProgress = 1.0
                            self.directTransferLabel = ""
                        }
                        return
                    }
                    let chunk = try handle.read(upToCount: chunkSize) ?? Data()
                    if chunk.isEmpty { break }
                    let body = CompanionWireMessage.audioChunkBody(streamID: joinStreamID, data: chunk)
                    await Self.sendFrameWithBackpressure(body, on: joinTarget)
                    sentBytes += Int64(chunk.count)
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastReport >= 0.10 || sentBytes >= offer.fileSize {
                        lastReport = now
                        let ratio = offer.fileSize > 0 ? min(1.0, Double(sentBytes) / Double(offer.fileSize)) : 0.5
                        await MainActor.run { [weak self] in
                            guard let self, self.joiningPeersByStreamID[joinStreamID] != nil else { return }
                            self.directTransferProgress = ratio
                            self.markUploadProgress(for: [peerID])
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.joiningPeersByStreamID[joinStreamID] != nil else { return }
                    self.send(.directStreamEnd(joinStreamID), to: peerID)
                    self.isTransferringToMac = false
                    self.directTransferProgress = 1.0
                    self.directTransferLabel = ""
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.send(.directStreamAbort(joinStreamID), to: peerID)
                    self.joiningPeersByStreamID.removeValue(forKey: joinStreamID)
                    self.activeJoinStreamIDs.remove(joinStreamID)
                    self.activeDirectPeerIDs.remove(peerID)
                    self.isTransferringToMac = false
                    self.directTransferProgress = 0
                    self.directTransferLabel = ""
                    self.player?.errorMessage = "Couldn't sync \(track.displayTitle) to \(targetName): \(error.localizedDescription)"
                }
            }
        }
    }

    /// Names one song in snapshots and stream offers. Only the path: a new cover isn't a new song.
    nonisolated static func trackHash(for track: Track) -> String { track.relativePath }

    /// FNV-1a 64-bit hash: the same text gives the same value in every launch (String.hashValue does not).
    nonisolated static func stableHash(_ text: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in text.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    private func buildOffer(streamID: UUID, track: Track, startPosition: Double, paused: Bool, waitForSyncStart: Bool) -> CompanionDirectTrackOffer {
        let sourceURL = track.url
        let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let actualSize = (attrs?[.size] as? NSNumber)?.int64Value ?? track.fileSize
        let hash = Self.trackHash(for: track)
        let cacheKey = "\(actualSize)_\(track.fileExtension)_\(Self.stableHash(track.filePath))"
        return CompanionDirectTrackOffer(
            streamID: streamID,
            trackHash: hash,
            cacheKey: cacheKey,
            fileExtension: track.fileExtension.isEmpty ? "flac" : track.fileExtension,
            fileSize: actualSize,
            title: track.displayTitle,
            artist: track.displayArtist,
            album: track.displayAlbum,
            formatName: track.formatName,
            formatDetail: track.formatDetail,
            qualityLabel: track.qualityLabel,
            duration: track.duration,
            sampleRate: track.sampleRate,
            bitDepth: track.bitDepth,
            channels: track.channels,
            cueStart: track.cueStart,
            cueEnd: track.cueEnd,
            startPosition: startPosition,
            paused: paused,
            waitForSyncStart: waitForSyncStart,
            dsdGainDB: track.isDSD ? player?.dsdGainDB(for: track) : nil
        )
    }

    /// Starts the receivers that have the file; the rest become late joiners of the same stream.
    private func handleDirectStreamReady(_ sid: UUID, from peerID: String) {
        if var barrier = syncBarrier, barrier.streamID == sid {
            barrier.markReady(peerID, at: Date().timeIntervalSince1970)
            syncBarrier = barrier
            if barrier.shouldFire(now: Date().timeIntervalSince1970) {
                firePendingSyncStart()
            }
        } else if sid == activeOutgoingStreamID, lateSyncPeerIDs.contains(peerID) {
            // Ready after the others started (big file, slow Wi-Fi): join them at the live position.
            lateSyncPeerIDs.remove(peerID)
            companionConnectLog.info("late receiver \(Self.shortID(peerID), privacy: .public) ready: starts live")
            sendLiveStart(to: peerID, streamID: sid, fallbackAnchor: nil)
        } else if let joinState = joiningPeersByStreamID.removeValue(forKey: sid), joinState.peerID == peerID {
            // Keep sid in activeJoinStreamIDs: this peer plays it to the end of the song, and its state
            // updates and end-of-song must still count if the first receiver leaves.
            let fallback: (position: Double, senderEpoch: Double)? = player?.isDirectMacOutput == true
                ? nil
                : (position: joinState.anchorPosition, senderEpoch: joinState.startedEpoch)
            sendLiveStart(to: peerID, streamID: sid, fallbackAnchor: fallback)
        }
    }

    private func firePendingSyncStart() {
        guard let barrier = syncBarrier, activeOutgoingStreamID == barrier.streamID else { return }
        let sid = barrier.streamID
        syncBarrier = nil
        syncBarrierTask?.cancel()
        syncBarrierTask = nil
        let late = barrier.late.intersection(activeDirectPeerIDs)
        lateSyncPeerIDs = late
        if !late.isEmpty {
            companionConnectLog.info("synced start: \(barrier.ready.count, privacy: .public) ready, \(late.count, privacy: .public) still loading (join live later)")
        }
        // Paused meanwhile: the ready ones wait paused; Play starts everybody.
        guard player?.isPlaying == true else { return }
        let startPos = barrier.position
        let startSenderEpoch = Date().timeIntervalSince1970 + 0.45
        syncStartAnchor = (streamID: sid, position: startPos, senderEpoch: startSenderEpoch)
        for pid in barrier.ready where activeDirectPeerIDs.contains(pid) {
            let offset = peerClockOffsets[pid]?.offset ?? 0.0
            send(.directControl(.startSynced(position: startPos, atLocalEpoch: startSenderEpoch + offset, streamID: sid)), to: pid)
        }
    }

    /// Starts one receiver at the song's live position (a late or returning receiver), by the freshest position a
    /// playing receiver reported, else the synced start, else this phone's own position.
    private func sendLiveStart(to peerID: String, streamID: UUID, fallbackAnchor: (position: Double, senderEpoch: Double)?) {
        guard let player, player.isPlaying else { return }
        let now = Date().timeIntervalSince1970
        let tSync = now + 0.45
        let fresh = peerPlaybackAnchors.filter { $0.value.isPlaying && (now - $0.value.senderEpoch) < 5.0 }
        let othersAnchor = fresh.filter { $0.key != peerID }.max(by: { $0.value.senderEpoch < $1.value.senderEpoch })?.value
        // A returning receiver that kept playing alone knows best where the song is.
        let ownAnchor = fresh[peerID]
        let anchorPos: Double
        let anchorEpoch: Double
        if let othersAnchor {
            anchorPos = othersAnchor.position
            anchorEpoch = othersAnchor.senderEpoch
        } else if let ownAnchor {
            anchorPos = ownAnchor.position
            anchorEpoch = ownAnchor.senderEpoch
        } else if let start = syncStartAnchor, start.streamID == activeOutgoingStreamID {
            anchorPos = start.position
            anchorEpoch = start.senderEpoch
        } else if let fallbackAnchor {
            anchorPos = fallbackAnchor.position
            anchorEpoch = fallbackAnchor.senderEpoch
        } else {
            anchorPos = player.position
            anchorEpoch = now
        }
        let targetPos = Self.interpolatedJoinPosition(
            anchorPosition: anchorPos,
            anchorSenderEpoch: anchorEpoch,
            targetSenderEpoch: tSync,
            duration: player.duration
        )
        let offset = peerClockOffsets[peerID]?.offset ?? 0.0
        send(.directControl(.startSynced(position: targetPos, atLocalEpoch: tSync + offset, streamID: streamID)), to: peerID)
    }

    private func markUploadProgress(for peerIDs: [String]) {
        let now = Date().timeIntervalSince1970
        for pid in peerIDs where peerConnections[pid] != nil {
            peerLastActivityEpoch[pid] = now
        }
    }

    /// Pings every 5 s go to the receivers in the group while the phone streams (or waits for one to come back).
    private func refreshPingPump() {
        guard !self.isReceiverRole else { return }
        let streaming = player?.isDirectMacOutput == true && (!activeDirectPeerIDs.isEmpty || isAwaitingDroppedReceiver)
        let targets = streaming ? readyPeerIDs.compactMap { peerChannels[$0] } : []
        pingPump.setTargets(targets, interval: Self.streamingPingIntervalSeconds)
    }

    private func refreshReconnectingReceivers() {
        let now = Date().timeIntervalSince1970
        rejoinBook.expire(now: now)
        let list = rejoinBook.reconnecting(now: now).map { CompanionPeerInfo(id: $0.key, name: $0.name, kind: $0.kind) }
        if list != reconnectingReceivers { reconnectingReceivers = list }
    }

    /// The group was changed or stopped by the user: nobody who dropped out comes back by itself.
    private func forgetDroppedReceivers() {
        rejoinBook.forgetAll()
        cancelSingleReceiverGrace()
        refreshReconnectingReceivers()
    }

    /// The user tapped a reconnecting receiver: leave it out.
    func forgetReconnectingReceiver(_ key: String) {
        rejoinBook.forget(key)
        refreshReconnectingReceivers()
        if rejoinBook.members.isEmpty, isAwaitingDroppedReceiver, activeDirectPeerIDs.isEmpty {
            giveUpOnDroppedReceiver(cause: "removed by user")
        }
    }

    private func startSingleReceiverGrace() {
        singleGraceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.singleGraceWork != nil else { return }
                self.singleGraceWork = nil
                guard self.activeDirectPeerIDs.isEmpty else { return }
                companionConnectLog.notice("timeout: only receiver not back within \(Int(Self.singleReceiverGraceSeconds), privacy: .public) s")
                self.giveUpOnDroppedReceiver(cause: "grace time over")
            }
        }
        singleGraceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.singleReceiverGraceSeconds, execute: work)
    }

    private func cancelSingleReceiverGrace() {
        singleGraceWork?.cancel()
        singleGraceWork = nil
    }

    private func giveUpOnDroppedReceiver(cause: String) {
        cancelSingleReceiverGrace()
        rejoinBook.forgetAll()
        refreshReconnectingReceivers()
        companionConnectLog.notice("stop: Hi-Res Direct off (\(cause, privacy: .public)); iPhone stays silent")
        cancelAllDirectTransfers(notifyRemoteStop: false)
        if player?.isDirectMacOutput == true {
            player?.handleDirectPeerDisconnected()
        }
        refreshPingPump()
    }

    func resyncAllDirectPeers() {
        guard !self.isReceiverRole, activeDirectPeerIDs.count > 1, let player, player.isPlaying else { return }
        let targets = activeDirectPeerIDs
        triggerClockBurst(for: targets)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, let self, let player = self.player, player.isPlaying,
                  self.activeDirectPeerIDs == targets else { return }
            let now = Date().timeIntervalSince1970
            let tSync = now + 0.45
            let freshestAnchor = self.peerPlaybackAnchors
                .filter { targets.contains($0.key) && $0.value.isPlaying && (now - $0.value.senderEpoch) < 5.0 }
                .max(by: { $0.value.senderEpoch < $1.value.senderEpoch })?
                .value
            let anchorPos = freshestAnchor?.position ?? player.position
            let anchorEpoch = freshestAnchor?.senderEpoch ?? now
            let targetPos = Self.interpolatedJoinPosition(
                anchorPosition: anchorPos,
                anchorSenderEpoch: anchorEpoch,
                targetSenderEpoch: tSync,
                duration: player.duration
            )
            for pid in targets {
                let offset = self.peerClockOffsets[pid]?.offset ?? 0.0
                self.send(.directControl(.startSynced(position: targetPos, atLocalEpoch: tSync + offset,
                                                      streamID: self.streamIDByPeerID[pid])), to: pid)
            }
        }
    }

    func sendDirectControl(_ ctrl: CompanionDirectControl) {
        guard !self.isReceiverRole, !activeDirectPeerIDs.isEmpty else { return }
        if case .seek(let seconds) = ctrl {
            // Positions reported before the seek are no use for a receiver that starts late.
            peerPlaybackAnchors.removeAll()
            syncStartAnchor = nil
            if syncBarrier != nil {
                // Still waiting for the files: start there instead.
                syncBarrier?.position = seconds
                return
            }
        }
        switch ctrl {
        case .resume where syncBarrier != nil:
            // The barrier starts everybody once the files are there.
            return
        case .resume where activeDirectPeerIDs.count > 1:
            let pos = player?.position ?? 0
            let startSenderEpoch = Date().timeIntervalSince1970 + 0.45
            syncStartAnchor = activeOutgoingStreamID.map { (streamID: $0, position: pos, senderEpoch: startSenderEpoch) }
            for pid in activeDirectPeerIDs {
                let offset = peerClockOffsets[pid]?.offset ?? 0.0
                send(.directControl(.startSynced(position: pos, atLocalEpoch: startSenderEpoch + offset,
                                                 streamID: streamIDByPeerID[pid])), to: pid)
            }
        case .seek(let seconds) where activeDirectPeerIDs.count > 1 && player?.isPlaying == true:
            let startSenderEpoch = Date().timeIntervalSince1970 + 0.45
            syncStartAnchor = activeOutgoingStreamID.map { (streamID: $0, position: seconds, senderEpoch: startSenderEpoch) }
            for pid in activeDirectPeerIDs {
                let offset = peerClockOffsets[pid]?.offset ?? 0.0
                send(.directControl(.startSynced(position: seconds, atLocalEpoch: startSenderEpoch + offset,
                                                 streamID: streamIDByPeerID[pid])), to: pid)
            }
        case .pause:
            for pid in activeDirectPeerIDs {
                send(.directControl(.pause), to: pid)
            }
        default:
            for pid in activeDirectPeerIDs {
                send(.directControl(ctrl), to: pid)
            }
        }
    }

    /// Stops direct playback on either a specific peer (`onlyPeerID`) or all active direct peers (`nil`).
    /// Returns `true` when zero direct peers remain active.
    @discardableResult
    func stopDirectStreamOnMac(onlyPeerID: String? = nil) -> Bool {
        guard !self.isReceiverRole else { return true }
        if let onlyID = onlyPeerID {
            let hadJoinTask = joinTasksByPeerID[onlyID] != nil
            joinTasksByPeerID[onlyID]?.cancel()
            joinTasksByPeerID.removeValue(forKey: onlyID)
            let joinIDs = joiningPeersByStreamID.filter { $0.value.peerID == onlyID }.map(\.key)
            for sid in joinIDs {
                joiningPeersByStreamID.removeValue(forKey: sid)
                activeJoinStreamIDs.remove(sid)
                skippedPeersByStreamID.removeValue(forKey: sid)
            }
            if hadJoinTask, !joinIDs.isEmpty, directTransferLabel.hasPrefix("Syncing") {
                isTransferringToMac = false
                directTransferProgress = 0
                directTransferLabel = ""
            }
            activeDirectPeerIDs.remove(onlyID)
            peerPlaybackAnchors.removeValue(forKey: onlyID)
            syncBarrier?.remove(onlyID)
            lateSyncPeerIDs.remove(onlyID)
            streamIDByPeerID.removeValue(forKey: onlyID)
            // Removed by the user (or it switched to its own music): never put back by itself.
            if let key = stableKeyByPeerID[onlyID] { rejoinBook.forget(key) }
            refreshReconnectingReceivers()
            companionConnectLog.info("stop: receiver \(Self.shortID(onlyID), privacy: .public) left the group")
            send(.directControl(.stop), to: onlyID)
            markPeerStoppedInLiveStatus(onlyID)
            if activeDirectPeerIDs.isEmpty {
                cancelAllDirectTransfers(notifyRemoteStop: false)
                refreshPingPump()
                return true
            }
            connectedPeerName = activeDirectSummaryName
            refreshPingPump()
            return false
        }
        companionConnectLog.info("stop: Hi-Res Direct stopped on iPhone")
        forgetDroppedReceivers()
        cancelAllDirectTransfers(notifyRemoteStop: true)
        for pid in peerConnections.keys {
            send(.directControl(.stop), to: pid)
            markPeerStoppedInLiveStatus(pid)
        }
        activeDirectPeerIDs.removeAll()
        peerPlaybackAnchors.removeAll()
        refreshConnectedReceivers()
        refreshPingPump()
        return true
    }

    private func markPeerStoppedInLiveStatus(_ peerID: String) {
        guard let live = peerLiveStatusByID[peerID], live.isPlaying else { return }
        peerLiveStatusByID[peerID] = CompanionPeerLiveStatus(
            routeName: live.routeName,
            routeSummary: live.routeName,
            outputRate: 0,
            isBitPerfect: false,
            isDoP: false,
            isBluetooth: live.isBluetooth,
            isPlaying: false
        )
    }

    func consumesFinishedStreamID(_ streamID: UUID) -> Bool {
        if activeOutgoingStreamID == streamID || activeJoinStreamIDs.contains(streamID) {
            activeOutgoingStreamID = nil
            activeJoinStreamIDs.removeAll()
            joiningPeersByStreamID.removeAll()
            return true
        }
        return false
    }

    private func cancelAllDirectTransfers(notifyRemoteStop: Bool) {
        outgoingTransferTask?.cancel()
        outgoingTransferTask = nil
        syncBarrierTask?.cancel()
        syncBarrierTask = nil
        syncBarrier = nil
        lateSyncPeerIDs.removeAll()
        syncStartAnchor = nil

        for task in joinTasksByPeerID.values {
            task.cancel()
        }
        joinTasksByPeerID.removeAll()

        if let sid = activeOutgoingStreamID {
            skippedPeersByStreamID.removeValue(forKey: sid)
            if notifyRemoteStop {
                for pid in activeDirectPeerIDs {
                    send(.directStreamAbort(sid), to: pid)
                }
            }
        }
        for (joinSid, state) in joiningPeersByStreamID {
            skippedPeersByStreamID.removeValue(forKey: joinSid)
            if notifyRemoteStop {
                send(.directStreamAbort(joinSid), to: state.peerID)
            }
        }
        joiningPeersByStreamID.removeAll()
        activeJoinStreamIDs.removeAll()
        peerPlaybackAnchors.removeAll()
        activeOutgoingStreamID = nil
        isTransferringToMac = false
        directTransferProgress = 0
        directTransferLabel = ""
    }

    /// Seals and sends one chunk; returns when the connection has taken it (the upload's back pressure).
    private nonisolated static func sendFrameWithBackpressure(_ body: Data, on target: StreamTarget) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let sent = target.channel.sendApp(body) { error in
                if error != nil {
                    target.connection.cancel()
                }
                continuation.resume()
            }
            if !sent { continuation.resume() }
        }
    }

    /// One receiver of an upload: its connection and its secure channel.
    private struct StreamTarget: @unchecked Sendable {
        let peerID: String
        let connection: NWConnection
        let channel: CompanionSecureChannel
    }

    // MARK: - Clock Sync (NTP-Style Minimum RTT Offset Calibration) & Liveness

    private func sendClockPingsToAllPeers() {
        guard !self.isReceiverRole else { return }
        let now = Date().timeIntervalSince1970
        var timedOutPeers: [(String, NWConnection)] = []
        for (pid, conn) in peerConnections {
            let lastActivity = peerLastActivityEpoch[pid] ?? 0
            if Self.isHeartbeatTimedOut(
                lastActivityEpoch: lastActivity,
                nowEpoch: now,
                timeoutSeconds: Self.heartbeatTimeoutSeconds
            ) {
                timedOutPeers.append((pid, conn))
            } else if readyPeerIDs.contains(pid) {
                send(.clockPing(id: UUID(), senderEpoch: now), to: pid)
            }
        }
        for (pid, conn) in timedOutPeers {
            companionConnectLog.notice("timeout: receiver \(Self.shortID(pid), privacy: .public) silent for \(Int(Self.heartbeatTimeoutSeconds), privacy: .public) s")
            handlePeerDisconnected(peerID: pid, expectedConnection: conn, reason: "heartbeat timeout")
            conn.cancel()
        }
    }

    private func calibratePeerOnReady(_ peerID: String) {
        send(.clockPing(id: UUID(), senderEpoch: Date().timeIntervalSince1970), to: peerID)
        Task { @MainActor [weak self] in
            for delay in [0.12, 0.24, 0.40, 0.65, 1.0] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, self.peerConnections[peerID] != nil else { return }
                self.send(.clockPing(id: UUID(), senderEpoch: Date().timeIntervalSince1970), to: peerID)
            }
        }
        ensureClockPingTimer()
    }

    private func triggerClockBurst(for peerIDs: Set<String>) {
        guard !self.isReceiverRole, !peerIDs.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        for pid in peerIDs where peerConnections[pid] != nil {
            send(.clockPing(id: UUID(), senderEpoch: now), to: pid)
        }
        Task { @MainActor [weak self] in
            for delay in [0.08, 0.16] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                let ts = Date().timeIntervalSince1970
                for pid in peerIDs where self.peerConnections[pid] != nil {
                    self.send(.clockPing(id: UUID(), senderEpoch: ts), to: pid)
                }
            }
        }
    }

    private func ensureClockPingTimer() {
        guard clockPingTimer == nil else { return }
        let t = Timer(timeInterval: 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sendClockPingsToAllPeers()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        clockPingTimer = t
    }

    // MARK: - Publisher Network Setup (iPhone)

    private func startPhonePublisher() {
        listenerWaitingWatchdogWork?.cancel()
        listenerWaitingWatchdogWork = nil
        listenerRestartWork?.cancel()
        listenerRestartWork = nil
        listenerIsWaiting = false
        if let existing = listener {
            listener = nil
            existing.cancel()
        }

        do {
            let l: NWListener
            if loopback != nil {
                // Tests: loopback only, no Bonjour service, any free port.
                let params = Self.makeTCPParameters()
                params.requiredInterfaceType = .loopback
                l = try NWListener(using: params)
            } else {
                l = try NWListener(using: Self.makeTCPParameters())
                // The fingerprint lets a Mac or iPad pick its own paired iPhone among several, before connecting.
                var txt = [HiResSecure.txtVersionKey: String(HiResSecure.version)]
                if let fingerprint = trustStore.fingerprint { txt[HiResSecure.txtFingerprintKey] = fingerprint }
                l.service = NWListener.Service(name: self.myName, type: Self.bonjourType, domain: nil,
                                               txtRecord: NWTXTRecord(txt))
            }
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.listener === l else { return }
                    switch state {
                    case .ready:
                        self.loopbackListenPort = l.port?.rawValue
                        self.listenerIsWaiting = false
                        self.listenerWaitingWatchdogWork?.cancel()
                        self.listenerWaitingWatchdogWork = nil
                        self.listenerRestartWork?.cancel()
                        self.listenerRestartWork = nil
                        if !self.isConnectedToPeer {
                            self.connectionStatusText = Self.phoneReadyText
                        }
                    case .waiting(let err):
                        self.listenerIsWaiting = true
                        if !self.isConnectedToPeer {
                            self.connectionStatusText = "Waiting for Local Network (\(err.localizedDescription))"
                        }
                        self.scheduleListenerWaitingWatchdog(for: l)
                    case .failed:
                        self.listenerIsWaiting = false
                        self.listenerWaitingWatchdogWork?.cancel()
                        self.listenerWaitingWatchdogWork = nil
                        self.listener = nil
                        l.cancel()
                        if !self.isConnectedToPeer {
                            self.connectionStatusText = "Restarting Hi-Res Connect…"
                        }
                        self.schedulePhonePublisherRestart()
                    case .cancelled:
                        self.listenerIsWaiting = false
                        self.listenerWaitingWatchdogWork?.cancel()
                        self.listenerWaitingWatchdogWork = nil
                        self.listener = nil
                    default:
                        break
                    }
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                Task { @MainActor [weak self] in
                    self?.acceptPeerConnection(conn)
                }
            }
            listener = l
            l.start(queue: netQueue)
        } catch {
            // Local network permission or interface not yet ready; retry automatically without interrupting playback.
            if !isConnectedToPeer {
                connectionStatusText = "Waiting for Local Network…"
            }
            schedulePhonePublisherRestart()
        }
    }

    private func scheduleListenerWaitingWatchdog(for targetListener: NWListener) {
        guard listenerWaitingWatchdogWork == nil else { return }
        let watchdog = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.listenerWaitingWatchdogWork = nil
                guard !self.isReceiverRole,
                      self.started,
                      self.listener === targetListener,
                      self.listenerIsWaiting else { return }
                self.startPhonePublisher()
            }
        }
        listenerWaitingWatchdogWork = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: watchdog)
    }

    private func schedulePhonePublisherRestart() {
        listenerRestartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.listenerRestartWork = nil
                guard !self.isReceiverRole, self.started, self.listener == nil else { return }
                self.startPhonePublisher()
            }
        }
        listenerRestartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    /// A receiver connects: nothing is listed, sent or taken until its handshake proves a device this iPhone
    /// trusts, or a pairing both people confirmed.
    private func acceptPeerConnection(_ conn: NWConnection) {
        guard pendingPeers.count < HiResSecure.maxPendingConnections, let key = try? trustStore.identityKey() else {
            companionConnectLog.notice("refused: too many connections in their handshake, or no identity yet")
            conn.cancel()
            return
        }
        let peerID = UUID().uuidString
        let store = trustStore
        let channel = CompanionSecureChannel(
            role: .responder, identity: key, name: myName, kind: myKind, receiverID: nil,
            isTrusted: { store.isTrusted($0) },
            transport: { data, done in
                conn.send(content: data, completion: .contentProcessed { error in done(error) })
            })
        pendingPeers[peerID] = PendingPeer(connection: conn, channel: channel)

        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    guard self.pendingPeers[peerID]?.connection === conn else { return }
                    self.armPendingTimeout(peerID, seconds: HiResSecure.handshakeSeconds, reason: "handshake time-out")
                case .failed(let err):
                    self.handlePeerDisconnected(peerID: peerID, expectedConnection: conn, reason: "failed: \(err.debugDescription)")
                case .cancelled:
                    self.handlePeerDisconnected(peerID: peerID, expectedConnection: conn, reason: "cancelled")
                default:
                    break
                }
            }
        }
        conn.start(queue: netQueue)
        receiveLoop(on: conn, channel: channel, isMacClient: false, peerID: peerID)
    }

    /// Closes a connection still in its handshake (or pairing) when it takes longer than `seconds`.
    private func armPendingTimeout(_ peerID: String, seconds: Double, reason: String) {
        pendingPeers[peerID]?.timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let pending = self.pendingPeers[peerID] else { return }
                companionConnectLog.notice("refused: receiver \(Self.shortID(peerID), privacy: .public): \(reason, privacy: .public)")
                if self.pairingPrompt?.connectionID == peerID {
                    self.pairingPrompt = nil
                    self.pairingNotice = "Pairing timed out. Try again."
                    pending.channel.declinePairing()
                }
                self.dropPending(peerID)
            }
        }
        pendingPeers[peerID]?.timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Ends a connection that never became trusted (after what was queued for it has gone out).
    private func dropPending(_ peerID: String, after delay: Double = 0) {
        guard let pending = pendingPeers.removeValue(forKey: peerID) else { return }
        pending.timeout?.cancel()
        pending.channel.close()
        if pairingPrompt?.connectionID == peerID { pairingPrompt = nil }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { pending.connection.cancel() }
        } else {
            pending.connection.cancel()
        }
    }

    /// iPhone: a handshake step from a receiver.
    private func handlePhoneChannelEvent(_ event: CompanionSecureChannel.Event, peerID: String) {
        guard let pending = pendingPeers[peerID] else { return }
        let channel = pending.channel
        switch event {
        case .oldPeer(let name):
            let label = name ?? "A Mac or iPad"
            companionConnectLog.notice("refused: receiver \(Self.shortID(peerID), privacy: .public) uses an older app (Build 30 or before)")
            noteOutdatedPeer(label)
            // Held open quietly: an older app reconnects at once when it is closed, and every few seconds after.
            let held = pendingPeers.values.filter { $0.channel.isOldPeer }.count
            if held > HiResSecure.maxHeldOldConnections {
                dropPending(peerID)
            } else {
                armPendingTimeout(peerID, seconds: HiResSecure.oldPeerHoldSeconds, reason: "older app, held long enough")
            }
        case .peerIdentified(let identity, let mode):
            let verdict = Self.phoneVerdict(mode: mode, trusted: trustStore.isTrusted(identity.publicKey),
                                            windowOpen: pairingWindowOpen,
                                            otherPairing: pairingPrompt != nil && pairingPrompt?.connectionID != peerID)
            companionConnectLog.info("handshake: receiver \(identity.fingerprint.prefix(8), privacy: .public) asks \(mode.rawValue, privacy: .public): \(verdict.rawValue, privacy: .public)")
            if verdict == .pairing, let code = channel.sendVerdict(.pairing) {
                pairingNotice = nil
                pairingPrompt = CompanionPairingPrompt(connectionID: peerID, name: identity.name, kind: identity.kind, code: code)
                armPendingTimeout(peerID, seconds: HiResSecure.pairingSeconds, reason: "pairing not confirmed in time")
            } else {
                channel.sendVerdict(verdict)
                if verdict == .accepted {
                    armPendingTimeout(peerID, seconds: HiResSecure.handshakeSeconds, reason: "no ready after accepted")
                } else {
                    if mode == .reconnect { pairingNotice = nil }
                    dropPending(peerID, after: 0.3)
                }
            }
        case .peerConfirmedPairing:
            if pairingPrompt?.connectionID == peerID { pairingPrompt?.peerConfirmed = true }
        case .established(let identity, let newlyPaired):
            if newlyPaired { completePairing(identity, peerID: peerID) }
            promotePendingPeer(peerID, identity: identity)
        case .declined:
            if pairingPrompt?.connectionID == peerID {
                pairingPrompt = nil
                pairingNotice = "\(pending.channel.peerIdentity?.name ?? "The other device") didn't pair."
            }
            dropPending(peerID)
        case .closed(let reason):
            companionConnectLog.notice("refused: receiver \(Self.shortID(peerID), privacy: .public): \(reason, privacy: .public)")
            if pairingPrompt?.connectionID == peerID {
                pairingPrompt = nil
                pairingNotice = "Pairing stopped. Try again."
            }
            dropPending(peerID)
        case .pairingCode, .refused:
            break
        }
    }

    /// The iPhone's answer to a receiver: known ones connect; a new one only pairs, only while Hi-Res Connect is
    /// open here, and one at a time.
    nonisolated static func phoneVerdict(mode: CompanionSecureChannel.Mode, trusted: Bool, windowOpen: Bool,
                                         otherPairing: Bool) -> CompanionSecureChannel.Verdict {
        switch mode {
        case .reconnect:
            return trusted ? .accepted : .unknown
        case .pair:
            guard windowOpen else { return .notOpen }
            return otherPairing ? .busy : .pairing
        }
    }

    /// Both people confirmed: the device is trusted from now on.
    private func completePairing(_ identity: CompanionSecureChannel.PeerIdentity, peerID: String?) {
        trustStore.trust(CompanionTrustedDevice(publicKey: identity.publicKey, name: identity.name, kind: identity.kind,
                                                receiverID: identity.receiverID, pairedAt: Date()))
        pairedDevices = trustStore.trustedDevices
        // Mac / iPad: out of "Other iPhones Nearby" at once, not only at Bonjour's next change.
        nearbyPhones = nearbyPhones.map { phone in
            var p = phone
            if p.fingerprint == identity.fingerprint { p.isPaired = true }
            return p
        }
        if pairingPrompt == nil || pairingPrompt?.connectionID == peerID || peerID == nil { pairingPrompt = nil }
        pairingNotice = "Paired with \(identity.name)."
        refusedPhoneFingerprints.remove(identity.fingerprint)
        companionConnectLog.notice("pairing: paired with \(identity.fingerprint.prefix(8), privacy: .public)")
    }

    /// A trusted receiver: listed and served from now on, as every connection was before Build 31.
    private func promotePendingPeer(_ peerID: String, identity: CompanionSecureChannel.PeerIdentity) {
        guard let pending = pendingPeers.removeValue(forKey: peerID) else { return }
        pending.timeout?.cancel()
        let conn = pending.connection
        peerConnections[peerID] = conn
        peerChannels[peerID] = pending.channel
        peerInfoByID[peerID] = CompanionPeerInfo(id: peerID, name: identity.name, kind: identity.kind)
        readyPeerIDs.insert(peerID)
        peerLastActivityEpoch[peerID] = Date().timeIntervalSince1970
        lastSentFullAssetHash = nil
        ensureClockPingTimer()
        refreshConnectedReceivers()
        companionConnectLog.info("connect: receiver \(Self.shortID(peerID), privacy: .public) ready (secure, \(identity.fingerprint.prefix(8), privacy: .public))")
        // Clock calibration only now: before the handshake nothing is sent.
        calibratePeerOnReady(peerID)
        refreshPingPump()
        if let p = player {
            broadcastCurrentState(from: p)
        }
    }

    private func noteOutdatedPeer(_ name: String) {
        if !outdatedPeerNames.contains(name) { outdatedPeerNames.append(name) }
        outdatedExpiryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.outdatedPeerNames = [] }
        }
        outdatedExpiryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: work)
    }

    /// Text for a device with an older app.
    nonisolated static func outdatedText(name: String, otherIsPhone: Bool) -> String {
        otherIsPhone
            ? "\(name) has an older Apex Hi-Res Player. Update it on the iPhone to connect."
            : "\(name) has an older Apex Hi-Res Player. Update it there to connect."
    }

    private func handlePeerDisconnected(peerID: String, expectedConnection: NWConnection, reason: String = "connection closed") {
        if let pending = pendingPeers[peerID], pending.connection === expectedConnection {
            if pairingPrompt?.connectionID == peerID {
                pairingPrompt = nil
                pairingNotice = "Pairing stopped: the connection closed."
            }
            dropPending(peerID)
            return
        }
        guard peerConnections[peerID] === expectedConnection else { return }
        peerChannels.removeValue(forKey: peerID)?.close()
        let info = peerInfoByID[peerID]
        let stableKey = stableKeyByPeerID.removeValue(forKey: peerID)
        streamIDByPeerID.removeValue(forKey: peerID)
        lateSyncPeerIDs.remove(peerID)
        peerConnections.removeValue(forKey: peerID)
        readyPeerIDs.remove(peerID)
        peerInfoByID.removeValue(forKey: peerID)
        peerLiveStatusByID.removeValue(forKey: peerID)
        peerRTTMillisecondsByID.removeValue(forKey: peerID)
        peerLastActivityEpoch.removeValue(forKey: peerID)
        peerClockOffsets.removeValue(forKey: peerID)
        peerClockSamples.removeValue(forKey: peerID)
        peerPlaybackAnchors.removeValue(forKey: peerID)
        joinTasksByPeerID[peerID]?.cancel()
        joinTasksByPeerID.removeValue(forKey: peerID)
        syncBarrier?.remove(peerID)

        let wasTargeted = activeDirectPeerIDs.remove(peerID) != nil
        if wasTargeted, let barrier = syncBarrier, barrier.shouldFire(now: Date().timeIntervalSince1970) {
            firePendingSyncStart()
        }
        refreshConnectedReceivers()
        if peerConnections.isEmpty {
            lastSentFullAssetHash = nil
            clockPingTimer?.invalidate()
            clockPingTimer = nil
        }
        let isStreaming = player?.isDirectMacOutput == true && player?.current != nil
        let action = Self.peerDropAction(wasTargeted: wasTargeted, remainingActiveCount: activeDirectPeerIDs.count, isStreaming: isStreaming)
        companionConnectLog.notice("drop: receiver \(Self.shortID(peerID), privacy: .public) (\(info?.kind.rawValue ?? "?", privacy: .public)): \(reason, privacy: .public); in group: \(wasTargeted, privacy: .public)")
        switch action {
        case .forget:
            if wasTargeted && activeDirectPeerIDs.isEmpty {
                cancelAllDirectTransfers(notifyRemoteStop: false)
                if player?.isDirectMacOutput == true {
                    player?.handleDirectPeerDisconnected()
                }
            }
        case .rememberKeepGroup, .rememberWithGrace:
            if let stableKey {
                rejoinBook.recordDrop(key: stableKey, name: info?.name ?? "Receiver", kind: info?.kind ?? .mac,
                                      at: Date().timeIntervalSince1970)
            }
            if action == .rememberWithGrace {
                if stableKey != nil {
                    // Not at once: a short drop must not end the music; the phone stays silent meanwhile.
                    startSingleReceiverGrace()
                } else {
                    giveUpOnDroppedReceiver(cause: "receiver without hello dropped")
                }
            }
        }
        refreshReconnectingReceivers()
        refreshPingPump()
    }

    private nonisolated static func shortID(_ id: String) -> String { String(id.prefix(8)) }

    /// A receiver that dropped out of the group says hello again: put it back into the stream at the live position.
    private func rejoinIfDropped(peerID: String, key: String) {
        guard let player, let track = player.current?.track else { return }
        let now = Date().timeIntervalSince1970
        guard !activeDirectPeerIDs.contains(peerID),
              rejoinBook.shouldRejoin(key: key, now: now, isStreaming: player.isDirectMacOutput) else { return }
        rejoinBook.forget(key)
        refreshReconnectingReceivers()
        cancelSingleReceiverGrace()
        // Live position: a playing receiver's latest report, else this phone's.
        let fresh = peerPlaybackAnchors.filter { $0.value.isPlaying && (now - $0.value.senderEpoch) < 5.0 }
        let livePosition: Double
        if let anchor = fresh.max(by: { $0.value.senderEpoch < $1.value.senderEpoch })?.value {
            livePosition = Self.interpolatedJoinPosition(anchorPosition: anchor.position, anchorSenderEpoch: anchor.senderEpoch,
                                                         targetSenderEpoch: now, duration: player.duration)
        } else {
            livePosition = player.position
        }
        companionConnectLog.notice("rejoin: receiver \(Self.shortID(peerID), privacy: .public) back in the group")
        joinPeerToActiveDirectStream(peerID: peerID, track: track, livePosition: livePosition, isPlaying: player.isPlaying)
    }

    private func refreshConnectedReceivers() {
        let sorted = peerInfoByID.values.sorted {
            if $0.kind != $1.kind {
                return $0.kind == .mac
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        connectedReceivers = sorted
        isConnectedToPeer = !peerConnections.isEmpty
        if !activeDirectPeerIDs.isEmpty {
            connectedPeerName = activeDirectSummaryName
        } else {
            connectedPeerName = sorted.first?.name
        }
        if isConnectedToPeer {
            connectionStatusText = "Connected to \(sorted.map(\.name).joined(separator: ", "))"
        } else {
            connectionStatusText = Self.phoneReadyText
        }
    }

    /// Only to a trusted receiver, sealed.
    private func send(_ message: CompanionWireMessage, to peerID: String) {
        guard let conn = peerConnections[peerID], let channel = peerChannels[peerID],
              let body = try? CompanionWireMessage.encodeBody(message) else { return }
        channel.sendApp(body) { error in
            if error != nil { conn.cancel() }
        }
    }

    private func sendToAllPeers(_ message: CompanionWireMessage) {
        guard !peerConnections.isEmpty, let body = try? CompanionWireMessage.encodeBody(message) else { return }
        for (pid, conn) in peerConnections {
            peerChannels[pid]?.sendApp(body) { error in
                if error != nil { conn.cancel() }
            }
        }
    }

    // MARK: - Receiver Browser & Remote Control (Mac & iPad)

    func sendRemoteCommand(_ cmd: CompanionRemoteCommand) {
        sendToMacPeer(.command(cmd))
    }

    func triggerPlayPauseFromMac() {
        if let player, player.isPlayingDirectRemote, activeDirectPeerIsSharedOrOnly {
            if remoteSnapshot?.isMultiRoom == true {
                sendRemoteCommand(.togglePlayPause)
            } else {
                player.togglePlayPause()
                sendMacPlaybackState(from: player)
            }
        } else {
            sendRemoteCommand(.togglePlayPause)
        }
    }

    private var activeDirectPeerIsSharedOrOnly: Bool { true }

    func triggerSeekFromMac(_ seconds: Double) {
        if let player, player.isPlayingDirectRemote {
            if remoteSnapshot?.isMultiRoom == true {
                sendRemoteCommand(.seek(seconds))
            } else {
                player.seek(to: seconds)
                sendMacPlaybackState(from: player)
            }
        } else {
            sendRemoteCommand(.seek(seconds))
        }
    }

    func sendMacPlaybackState(from player: PlayerController) {
        guard self.isReceiverRole,
              player.isPlayingDirectRemote,
              !isReceivingDirectStream,
              let sid = player.directRemoteStreamID else { return }
        let routeName = AudioSessionManager.routeName
        let summary = player.status.summary.isEmpty ? routeName : "\(routeName) · \(player.status.summary)"
        let bitPerfect = player.status.isBitPerfect || player.status.isDoP
        let exactPos = player.exactPosition
        let nowEpoch = Date().timeIntervalSince1970

        if var snap = remoteSnapshot {
            snap.isPlaying = player.isPlaying
            snap.anchorPosition = exactPos
            snap.anchorTimestamp = nowEpoch
            snap.duration = max(snap.duration, player.duration)
            if snap.isMultiRoom == true {
                snap.routeSummary = "Synced · \(self.myName) (\(routeName))"
            } else {
                snap.routeSummary = summary
                snap.activeDirectReceiverName = self.myName
            }
            snap.isDirectHiResStream = true
            snap.isBitPerfect = bitPerfect
            if Self.shouldMutateRemoteSnapshot(previous: remoteSnapshot, next: snap, at: nowEpoch) {
                remoteSnapshot = snap
            }
        }

        let state = CompanionMacPlaybackState(
            streamID: sid,
            isPlaying: player.isPlaying,
            position: exactPos,
            duration: player.duration,
            outputRate: player.status.outputRate,
            isBitPerfect: bitPerfect,
            isDoP: player.status.isDoP,
            routeSummary: summary,
            reportedAtEpoch: nowEpoch,
            routeName: routeName,
            isBluetooth: AudioSessionManager.isBluetoothOutput
        )
        sendToMacPeer(.macPlaybackState(state))
    }

    /// Only to the trusted iPhone, sealed.
    private func sendToMacPeer(_ message: CompanionWireMessage) {
        guard let conn = clientConnection, let channel = clientChannel,
              let body = try? CompanionWireMessage.encodeBody(message) else { return }
        channel.sendApp(body) { error in
            if error != nil { conn.cancel() }
        }
    }

    private func startMacBrowser() {
        if let endpoint = loopback?.senderEndpoint {
            // Tests: the sender's address is known; no Bonjour.
            guard started, !loopbackAutoConnectHeld else { return }
            lastDiscoveredEndpoint = endpoint
            lastDiscoveredFingerprint = nil  // tests: no Bonjour record, so no fingerprint to expect
            if clientConnection == nil { connectToDiscoveredEndpoint(endpoint) }
            return
        }
        // With the TXT record: the iPhone's fingerprint, to pick the paired one before connecting.
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: Self.bonjourType, domain: nil), using: Self.makeTCPParameters())
        b.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.browser === b else { return }
                switch state {
                case .ready:
                    if !self.isConnectedToPeer && !self.clientConnectionIsActive {
                        self.refreshReceiverStatus()
                    }
                case .waiting(let err):
                    if Self.isLocalNetworkDenied(error: err, unsatisfiedReason: nil) {
                        self.noteLocalNetworkBlocked(where: "browser")
                    }
                    if !self.isConnectedToPeer && !self.clientConnectionIsActive {
                        self.refreshReceiverStatus(self.receiverWaitingText(fallback: "Waiting for Local Network (\(err.localizedDescription))"))
                    }
                    self.scheduleBrowserRestart()
                case .failed(let err):
                    if Self.isLocalNetworkDenied(error: err, unsatisfiedReason: nil) {
                        self.noteLocalNetworkBlocked(where: "browser")
                    }
                    self.browser?.cancel()
                    self.browser = nil
                    self.bonjourPeerVisible = false
                    if !self.isConnectedToPeer && !self.clientConnectionIsActive {
                        self.refreshReceiverStatus("Reconnecting local network…")
                    }
                    self.scheduleBrowserRestart()
                default:
                    break
                }
            }
        }
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                self?.handleBrowseResults(results)
            }
        }
        b.start(queue: netQueue)
        browser = b
    }

    private func ensureReceiverLivenessTimer() {
        guard self.isReceiverRole, receiverLivenessTimer == nil else { return }
        // Every 5 s: a dead iPhone is found within 35 s (30 s silence + one check).
        let t = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkReceiverLiveness()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        receiverLivenessTimer = t
    }

    private func checkReceiverLiveness() {
        guard self.isReceiverRole, isConnectedToPeer else { return }
        let now = Date().timeIntervalSince1970
        guard Self.isHeartbeatTimedOut(
            lastActivityEpoch: lastServerActivityEpoch,
            nowEpoch: now,
            timeoutSeconds: Self.heartbeatTimeoutSeconds
        ) else { return }
        companionConnectLog.notice("timeout: iPhone silent for \(Int(Self.heartbeatTimeoutSeconds), privacy: .public) s, reconnecting")
        reconnectNow()
    }

    private func scheduleBrowserRestart() {
        browserRestartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isReceiverRole, !self.isConnectedToPeer else { return }
                self.browser?.cancel()
                self.browser = nil
                self.startMacBrowser()
            }
        }
        browserRestartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    private func scheduleReceiverReconnect() {
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isReceiverRole, self.clientConnection == nil else { return }
                if self.loopback?.senderEndpoint != nil && self.loopbackAutoConnectHeld { return }
                if let endpoint = self.lastDiscoveredEndpoint, self.consecutiveFailedReconnects < 1 {
                    self.consecutiveFailedReconnects += 1
                    self.connectToDiscoveredEndpoint(endpoint, expectedFingerprint: self.lastDiscoveredFingerprint)
                } else {
                    self.consecutiveFailedReconnects = 0
                    self.lastDiscoveredEndpoint = nil
                    self.clientEndpoint = nil
                    self.browser?.cancel()
                    self.browser = nil
                    self.startMacBrowser()
                }
            }
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    /// What one Bonjour result says about the iPhone: its name, fingerprint and whether it is Build 31 or newer.
    nonisolated static func phoneInfo(name: String, txt: [String: String]?) -> (name: String, fingerprint: String?, outdated: Bool) {
        let fingerprint = txt?[HiResSecure.txtFingerprintKey].flatMap { value -> String? in
            let clean = value.lowercased()
            return clean.count == 16 && clean.allSatisfy(\.isHexDigit) ? clean : nil
        }
        return (name, fingerprint, txt?[HiResSecure.txtVersionKey] == nil)
    }

    /// Build 32: the receiver's status line, from what it sees and does. The one place it is made, so no other
    /// text ("Searching…", "Reconnecting…") can stand while an unpaired iPhone is in view and no paired one is.
    /// `fallback` is what the caller would say about its own step (waiting, reconnecting); it is used only when it
    /// is not misleading: when a paired iPhone is in view, or no iPhone at all.
    nonisolated static func receiverStatusText(phones: [CompanionNearbyPhone], refused: Set<String>,
                                               pairingWith: String?, connectedTo: String?,
                                               fallback: String? = nil) -> String {
        if let connectedTo { return "Connected to \(connectedTo)" }
        if let pairingWith { return "Pairing with \(pairingWith)…" }
        if let mine = autoConnectChoice(phones, refused: refused) {
            return fallback ?? "Connecting to \(mine.name)…"
        }
        let unpaired = phones.filter { !$0.isPaired }
        let ready = unpaired.filter { !$0.isOutdated }
        if ready.count == 1 { return "\(ready[0].name) found. Tap Pair… to connect." }
        if ready.count > 1 { return "iPhones found. Tap Pair… next to yours." }
        let outdated = phones.filter(\.isOutdated)
        if outdated.count == 1 { return "\(outdated[0].name) needs the latest Apex Hi-Res Player." }
        if outdated.count > 1 { return "The iPhones nearby need the latest Apex Hi-Res Player." }
        if phones.isEmpty { return fallback ?? "Searching for iPhone on Wi-Fi…" }
        return "No paired iPhone found"
    }

    /// Receiver: sets the status line from the state now (see `receiverStatusText`).
    private func refreshReceiverStatus(_ fallback: String? = nil) {
        connectionStatusText = Self.receiverStatusText(
            phones: nearbyPhones, refused: refusedPhoneFingerprints,
            pairingWith: clientPairingMode ? clientPairingName : nil,
            connectedTo: isConnectedToPeer ? (connectedPeerName ?? "iPhone") : nil,
            fallback: fallback)
    }

    /// iPhone (Build 32): the header while no Mac or iPad is connected. Never "Searching": the iPhone waits to be
    /// found. A problem the status line reports (local network, restarting) is kept.
    nonisolated static func phoneIdleHeader(pairedCount: Int, status: String) -> (title: String, subtitle: String) {
        let subtitle: String
        if status != phoneReadyText {
            subtitle = status
        } else if pairedCount == 0 {
            subtitle = "On the Mac or iPad, open Hi-Res Connect and tap Pair…"
        } else {
            subtitle = "Waiting for your paired Mac or iPad. Open Apex Hi-Res Player on it."
        }
        return ("Ready to Connect", subtitle)
    }

    nonisolated static let phoneReadyText = "Ready for Mac / iPad"

    /// The iPhone to connect to by itself: the first in the usual order that is paired here and has not turned
    /// this device away. Never an unknown iPhone, even when it sorts first.
    nonisolated static func autoConnectChoice(_ phones: [CompanionNearbyPhone], refused: Set<String>) -> CompanionNearbyPhone? {
        phones.first { phone in
            guard phone.isPaired, !phone.isOutdated, let fingerprint = phone.fingerprint else { return false }
            return !refused.contains(fingerprint)
        }
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        let sorted = results.sorted { a, b in
            String(describing: a.endpoint) < String(describing: b.endpoint)
        }
        var phones: [CompanionNearbyPhone] = []
        var endpoints: [String: NWEndpoint] = [:]
        for result in sorted {
            var serviceName = "iPhone"
            if case let .service(name, _, _, _) = result.endpoint { serviceName = name }
            var txt: [String: String]?
            if case let .bonjour(record) = result.metadata { txt = record.dictionary }
            let info = Self.phoneInfo(name: serviceName, txt: txt)
            let id = String(describing: result.endpoint)
            endpoints[id] = result.endpoint
            let paired = info.fingerprint.map { trustStore.trustedDevice(fingerprint: $0) != nil } ?? false
            phones.append(CompanionNearbyPhone(id: id, name: info.name, fingerprint: info.fingerprint,
                                               isOutdated: info.outdated, isPaired: paired))
        }
        browseEndpoints = endpoints
        if phones != nearbyPhones { nearbyPhones = phones }
        bonjourPeerVisible = !sorted.isEmpty
        guard let choice = Self.autoConnectChoice(phones, refused: refusedPhoneFingerprints),
              let endpoint = endpoints[choice.id] else {
            if sorted.isEmpty { clearLocalNetworkNoticeForGonePeer() }
            lastDiscoveredEndpoint = nil
            if clientConnection == nil {
                consecutiveFailedReconnects = 0
                refreshReceiverStatus()
                if sorted.isEmpty { scheduleBrowserRestart() }
            }
            return
        }
        browserRestartWork?.cancel()
        browserRestartWork = nil
        if lastDiscoveredEndpoint != endpoint {
            consecutiveFailedReconnects = 0
        }
        lastDiscoveredEndpoint = endpoint
        lastDiscoveredFingerprint = choice.fingerprint
        // A different first endpoint (another interface, a second address) never replaces a healthy connection,
        // nor a pairing the person started.
        guard clientPairingMode == false else { return }
        guard Self.shouldReplaceClientConnection(
            sameEndpoint: clientEndpoint == endpoint,
            hasConnection: clientConnection != nil,
            connectionIsActive: clientConnectionIsActive,
            isConnected: isConnectedToPeer,
            lastActivityEpoch: lastServerActivityEpoch,
            nowEpoch: Date().timeIntervalSince1970,
            heartbeatSeconds: Self.heartbeatTimeoutSeconds
        ) else { return }
        connectToDiscoveredEndpoint(endpoint, expectedFingerprint: choice.fingerprint)
    }

    /// Receiver: connects to an iPhone. `.reconnect` (by itself) only to a paired one; `.pair` only when the
    /// person tapped Pair… for it.
    private func connectToDiscoveredEndpoint(_ endpoint: NWEndpoint, mode: CompanionSecureChannel.Mode = .reconnect,
                                             expectedFingerprint: String? = nil) {
        browserRestartWork?.cancel()
        browserRestartWork = nil
        reconnectWork?.cancel()
        waitingWatchdogWork?.cancel()
        clientHandshakeWork?.cancel()
        clientChannel?.close()
        clientChannel = nil
        clientConnection?.cancel()
        clientEndpoint = endpoint
        clientConnectionIsActive = true
        clientPairingMode = mode == .pair
        guard let key = try? trustStore.identityKey() else {
            companionConnectLog.notice("connect: identity not readable yet, trying again later")
            clientConnectionIsActive = false
            if mode == .pair {
                clientPairingMode = false
                endPairingStart()
                pairingNotice = "This device's pairing key isn't ready yet. Try Pair… again in a moment."
            }
            scheduleReceiverReconnect()
            return
        }

        let peerLabel: String
        if case let .service(name, _, _, _) = endpoint {
            peerLabel = name
        } else {
            peerLabel = "iPhone"
        }

        refreshReceiverStatus("Connecting to \(peerLabel)…")
        let params = Self.makeTCPParameters()
        if loopback != nil { params.requiredInterfaceType = .loopback }  // tests only
        let conn = NWConnection(to: endpoint, using: params)
        let store = trustStore
        let channel = CompanionSecureChannel(
            role: .initiator, mode: mode, identity: key, name: myName, kind: myKind, receiverID: myReceiverID,
            expectedPeerKey: Self.expectedPeerKey(mode: mode, fingerprint: expectedFingerprint, store: store),
            isTrusted: { store.isTrusted($0) },
            transport: { data, done in
                conn.send(content: data, completion: .contentProcessed { error in done(error) })
            })
        clientConnection = conn
        clientChannel = channel
        stopLocalNetworkCheck()

        #if targetEnvironment(macCatalyst)
        // Only looks: the system's own word that local network privacy says no, also while still preparing.
        conn.pathUpdateHandler = { [weak self] path in
            guard path.unsatisfiedReason == .localNetworkDenied else { return }
            Task { @MainActor [weak self] in
                guard let self, self.clientConnection === conn, !self.isConnectedToPeer else { return }
                self.noteLocalNetworkBlocked(where: "connection path")
            }
        }
        #endif

        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.clientConnection === conn else { return }
                if state != .preparing { self.stopLocalNetworkCheck() }
                switch state {
                case .preparing:
                    self.refreshReceiverStatus("Connecting to \(peerLabel)…")
                    self.startLocalNetworkCheck(for: conn)
                case .waiting(let err):
                    if Self.isLocalNetworkDenied(error: err, unsatisfiedReason: conn.currentPath?.unsatisfiedReason) {
                        self.noteLocalNetworkBlocked(where: "connection")
                    }
                    self.refreshReceiverStatus(self.receiverWaitingText(fallback: "Waiting for \(peerLabel) (\(err.localizedDescription))"))
                    self.waitingWatchdogWork?.cancel()
                    let watchdog = DispatchWorkItem { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.clientConnection === conn, !self.isConnectedToPeer else { return }
                            self.clientConnectionIsActive = false
                            conn.cancel()
                        }
                    }
                    self.waitingWatchdogWork = watchdog
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6.0, execute: watchdog)
                case .ready:
                    // The network allowed the connection; the iPhone is trusted only after the handshake.
                    self.waitingWatchdogWork?.cancel()
                    self.connectedSinceLaunch = true
                    self.localNetworkBlocked = false
                    self.localNetworkBlockedByBrowser = false
                    self.localNetworkMaybeBlocked = false
                    channel.start()
                    self.armClientHandshakeTimeout(seconds: HiResSecure.handshakeSeconds, for: conn)
                case .failed, .cancelled:
                    let hadReachedReady = self.isConnectedToPeer
                    self.clientHandshakeWork?.cancel()
                    channel.close()
                    self.clientChannel = nil
                    let wasPairing = self.clientPairingMode
                    self.clientPairingMode = false
                    if wasPairing, self.pairingPrompt?.connectionID == "iphone" {
                        self.pairingPrompt = nil
                        if self.pairingNotice == nil { self.pairingNotice = "Pairing stopped: the connection closed." }
                    }
                    // Build 32: a Pair… tap whose connection ended before any answer says so (it used to end quietly).
                    if wasPairing, self.pairingStartPhoneID != nil {
                        if self.pairingNotice == nil { self.pairingNotice = Self.pairingNoAnswerText(phoneName: self.clientPairingName) }
                        self.endPairingStart()
                    }
                    let failure: NWError? = { if case .failed(let e) = state { return e } else { return nil } }()
                    let denied = Self.isLocalNetworkDenied(error: failure, unsatisfiedReason: conn.currentPath?.unsatisfiedReason)
                    if denied { self.noteLocalNetworkBlocked(where: "connection") }
                    companionConnectLog.notice("drop: iPhone connection \(failure == nil ? "cancelled" : "failed: \(failure!.debugDescription)", privacy: .public)\(denied ? " (local network blocked)" : "", privacy: .public); was connected: \(hadReachedReady, privacy: .public)")
                    self.waitingWatchdogWork?.cancel()
                    self.clientConnection = nil
                    self.clientConnectionIsActive = false
                    if !hadReachedReady {
                        self.consecutiveFailedReconnects += 1
                    }
                    self.resetMacClientState()
                    self.refreshReceiverStatus(self.receiverWaitingText(fallback: "Reconnecting to \(peerLabel)…"))
                    self.scheduleReceiverReconnect()
                default:
                    break
                }
            }
        }
        conn.start(queue: netQueue)
        receiveLoop(on: conn, channel: channel, isMacClient: true, peerID: nil)
    }

    /// The iPhone key a connection must meet: on a reconnect to a chosen paired iPhone, its key; never when pairing
    /// (the person compares the code instead), and none without a fingerprint (the trust check still applies).
    nonisolated static func expectedPeerKey(mode: CompanionSecureChannel.Mode, fingerprint: String?,
                                            store: CompanionTrustStore) -> Data? {
        guard mode == .reconnect, let fingerprint else { return nil }
        return store.trustedDevice(fingerprint: fingerprint)?.publicKey
    }

    /// Receiver: the handshake (or the pairing) must end in time, or the connection is closed.
    private func armClientHandshakeTimeout(seconds: Double, for conn: NWConnection) {
        clientHandshakeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.clientConnection === conn, self.clientChannel?.isEstablished != true else { return }
                companionConnectLog.notice("timeout: handshake or pairing with the iPhone not finished in time")
                if self.pairingPrompt != nil {
                    self.pairingPrompt = nil
                    self.pairingNotice = "Pairing timed out. Try again."
                    self.clientChannel?.declinePairing()
                }
                conn.cancel()
            }
        }
        clientHandshakeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Receiver: a handshake step with the iPhone.
    private func handleReceiverChannelEvent(_ event: CompanionSecureChannel.Event, conn: NWConnection) {
        guard let channel = clientChannel else { return }
        switch event {
        case .established(let identity, let newlyPaired):
            clientHandshakeWork?.cancel()
            endPairingStart()
            if newlyPaired { completePairing(identity, peerID: "iphone") }
            clientPairingMode = false
            refusedPhoneFingerprints.remove(identity.fingerprint)
            receiverLinkTrusted(identity)
        case .pairingCode(let code, let identity):
            endPairingStart()
            pairingNotice = nil
            pairingPrompt = CompanionPairingPrompt(connectionID: "iphone", name: identity.name, kind: identity.kind, code: code)
            armClientHandshakeTimeout(seconds: HiResSecure.pairingSeconds, for: conn)
        case .peerConfirmedPairing:
            if pairingPrompt?.connectionID == "iphone" { pairingPrompt?.peerConfirmed = true }
        case .refused(let verdict):
            endPairingStart()
            let name = channel.peerIdentity?.name ?? "The iPhone"
            pairingNotice = Self.refusalText(verdict, phoneName: name)
            if verdict == .unknown, let fingerprint = channel.peerIdentity?.fingerprint {
                // It no longer knows this device: not again by itself, and no music from it plays on.
                refusedPhoneFingerprints.insert(fingerprint)
                // Its signed answer: it removed this device, so it goes from this side's Paired Devices too, and
                // Pair… shows next to it again.
                if trustStore.trustedDevice(fingerprint: fingerprint) != nil {
                    trustStore.remove(fingerprint: fingerprint)
                    pairedDevices = trustStore.trustedDevices
                    nearbyPhones = nearbyPhones.map { phone in
                        var p = phone
                        if p.fingerprint == fingerprint { p.isPaired = false }
                        return p
                    }
                }
                if player?.isPlayingDirectRemote == true {
                    directRemoteTrackHash = nil
                    player?.stopDirectRemotePlayback()
                    BackgroundStandbyAudio.shared.setRemoteReceivingSessionActive(false)
                }
            }
            if loopback != nil { loopbackAutoConnectHeld = true }
            // Not straight back to the same iPhone: only Bonjour, which skips the ones that turned us away.
            lastDiscoveredEndpoint = nil
        case .declined:
            endPairingStart()
            pairingPrompt = nil
            pairingNotice = "\(channel.peerIdentity?.name ?? "The iPhone") didn't pair."
        case .oldPeer:
            endPairingStart()
            let name: String = {
                if case let .service(n, _, _, _)? = clientEndpoint { return n }
                return "This iPhone"
            }()
            pairingNotice = Self.outdatedText(name: name, otherIsPhone: true)
            if loopback != nil { loopbackAutoConnectHeld = true }
            lastDiscoveredEndpoint = nil
            if let id = clientEndpoint.map({ String(describing: $0) }),
               let fingerprint = nearbyPhones.first(where: { $0.id == id })?.fingerprint {
                refusedPhoneFingerprints.insert(fingerprint)
            }
        case .closed(let reason):
            companionConnectLog.notice("drop: secure link with the iPhone: \(reason, privacy: .public)")
        case .peerIdentified:
            break
        }
    }

    /// Text for an iPhone that said no.
    nonisolated static func refusalText(_ verdict: CompanionSecureChannel.Verdict, phoneName: String) -> String {
        switch verdict {
        case .unknown:
            return "\(phoneName) doesn't know this device any more. To connect again, open Hi-Res Connect on the iPhone and tap Pair… here."
        case .notOpen:
            return "Open Hi-Res Connect on \(phoneName) first, then tap Pair… again."
        case .busy:
            return "\(phoneName) is pairing with another device. Try again in a minute."
        case .accepted, .pairing:
            return ""
        }
    }

    /// Receiver: the iPhone is trusted; everything a connection did before Build 31 starts now.
    private func receiverLinkTrusted(_ identity: CompanionSecureChannel.PeerIdentity) {
        cancelOrphanDirectPlaybackStopTimer()
        consecutiveFailedReconnects = 0
        isConnectedToPeer = true
        lastServerActivityEpoch = Date().timeIntervalSince1970
        ensureReceiverLivenessTimer()
        connectedPeerName = identity.name
        connectionStatusText = "Connected to \(identity.name)"
        companionConnectLog.info("connect: connected to iPhone \(identity.fingerprint.prefix(8), privacy: .public) (playing here: \(self.player?.isPlayingDirectRemote == true, privacy: .public))")
        sendToMacPeer(myHello)
        sendReceiverRouteInfo()
        if let player, player.isPlayingDirectRemote {
            sendMacPlaybackState(from: player)
        }
        // The song ended while the iPhone was away: tell it now, so it moves on.
        if let finished = pendingFinishedStreamID {
            pendingFinishedStreamID = nil
            sendRemoteCommand(.directTrackFinished(finished))
        }
    }

    private func resetMacClientState(stopDirectPlayback: Bool = false) {
        cancelProbe()
        // The whole file is here: a playing (or paused) receiver keeps its song while it reconnects. It stops on an
        // explicit stop, or when the song has ended and no iPhone is back within 30 s.
        let keepDirect = !stopDirectPlayback && player?.isPlayingDirectRemote == true
        isConnectedToPeer = false
        lastServerActivityEpoch = 0
        receiverLivenessTimer?.invalidate()
        receiverLivenessTimer = nil
        connectedPeerName = nil
        if !keepDirect {
            remoteSnapshot = nil
            remoteArtworkImage = nil
            cachedArtworkHash = nil
            cachedArtworkData = nil
        }
        adoptedStreamID = nil
        if keepDirect {
            if player?.isPlaying == true {
                cancelOrphanDirectPlaybackStopTimer()
                companionConnectLog.info("iPhone gone: playing on to the end of the song while reconnecting")
            } else {
                scheduleOrphanDirectPlaybackStopTimer(after: Self.orphanAfterSongEndSeconds, cause: "paused and no iPhone back")
            }
        } else {
            cancelOrphanDirectPlaybackStopTimer()
            directRemoteTrackHash = nil
            if player?.isPlayingDirectRemote == true {
                companionConnectLog.info("stop: explicit stop while disconnecting")
                player?.stopDirectRemotePlayback()
            }
        }
        abortIncomingDirectTransfer()
    }

    /// Receiver: its song ended. If no iPhone hears about it, remember it for the reconnect, and stop in 30 s.
    func receiverSongEnded(streamID: UUID) {
        guard self.isReceiverRole else { return }
        if isConnectedToPeer, clientConnection != nil {
            sendRemoteCommand(.directTrackFinished(streamID))
        } else {
            pendingFinishedStreamID = streamID
            scheduleOrphanDirectPlaybackStopTimer(after: Self.orphanAfterSongEndSeconds, cause: "song ended, no iPhone back")
        }
    }

    private func scheduleOrphanDirectPlaybackStopTimer(after seconds: Double, cause: String) {
        cancelOrphanDirectPlaybackStopTimer()
        let token = UUID()
        orphanDirectPlaybackStopToken = token
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.orphanDirectPlaybackStopToken == token else { return }
                self.orphanDirectPlaybackStopWork = nil
                guard self.isReceiverRole, !self.isConnectedToPeer else { return }
                if self.player?.isPlayingDirectRemote == true {
                    companionConnectLog.notice("stop: \(cause, privacy: .public)")
                    self.directRemoteTrackHash = nil
                    self.pendingFinishedStreamID = nil
                    self.player?.stopDirectRemotePlayback()
                    BackgroundStandbyAudio.shared.setRemoteReceivingSessionActive(false)
                    self.remoteSnapshot = nil
                    self.remoteArtworkImage = nil
                    self.cachedArtworkHash = nil
                    self.cachedArtworkData = nil
                }
            }
        }
        orphanDirectPlaybackStopWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func noteLocalNetworkBlocked(where place: String) {
        if !localNetworkBlocked {
            companionConnectLog.notice("drop: local network blocked by system privacy (\(place, privacy: .public)); retrying, playback goes on")
        }
        localNetworkBlocked = true
        if place == "browser" { localNetworkBlockedByBrowser = true }
        localNetworkMaybeBlocked = false
    }

    /// Mac: looks at a connection that stays in preparing, first after 8 s, then every 2 s while it still does.
    private func startLocalNetworkCheck(for conn: NWConnection) {
        #if targetEnvironment(macCatalyst)
        guard loopback == nil, clientPreparingSince == nil else { return }
        clientPreparingSince = Date()
        scheduleLocalNetworkCheck(for: conn, after: Self.localNetworkGuessAfterSeconds)
        #endif
    }

    private func scheduleLocalNetworkCheck(for conn: NWConnection, after seconds: Double) {
        localNetworkCheckWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.clientConnection === conn, let since = self.clientPreparingSince else { return }
                let block = Self.localNetworkBlock(
                    connectionState: conn.state,
                    secondsPreparing: Date().timeIntervalSince(since),
                    peerVisibleInBonjour: self.bonjourPeerVisible,
                    unsatisfiedReason: conn.currentPath?.unsatisfiedReason,
                    connectedSinceLaunch: self.connectedSinceLaunch
                )
                switch block {
                case .certain:
                    self.noteLocalNetworkBlocked(where: "connection")
                case .probably:
                    if !self.localNetworkBlocked && !self.localNetworkMaybeBlocked {
                        companionConnectLog.notice("connect: still preparing after \(Int(Self.localNetworkGuessAfterSeconds), privacy: .public) s with the iPhone seen on Bonjour; local network may be blocked")
                        self.localNetworkMaybeBlocked = true
                    }
                case .none:
                    self.localNetworkMaybeBlocked = false
                }
                if conn.state == .preparing {
                    self.scheduleLocalNetworkCheck(for: conn, after: 2.0)
                }
            }
        }
        localNetworkCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// The connection left preparing (or was replaced): the guess no longer holds.
    private func stopLocalNetworkCheck() {
        localNetworkCheckWork?.cancel()
        localNetworkCheckWork = nil
        clientPreparingSince = nil
        localNetworkMaybeBlocked = false
    }

    /// Bonjour no longer sees the iPhone: whatever the connection said goes. A block the browser itself reported stays.
    private func clearLocalNetworkNoticeForGonePeer() {
        localNetworkMaybeBlocked = false
        if !localNetworkBlockedByBrowser { localNetworkBlocked = false }
    }

    /// The status line of a receiver that is not connected: calm while its music goes on.
    private func receiverWaitingText(fallback: String) -> String {
        // The local-network line itself is shown under this one, with its button.
        if player?.isPlayingDirectRemote == true {
            return "Reconnecting to iPhone…"
        }
        return fallback
    }

    /// Opens the system page where Local Network access is switched on.
    func openLocalNetworkSettings() {
        #if targetEnvironment(macCatalyst)
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")
        #else
        let url = URL(string: UIApplication.openSettingsURLString)
        #endif
        if let url { UIApplication.shared.open(url) }
    }

    private func cancelOrphanDirectPlaybackStopTimer() {
        orphanDirectPlaybackStopWork?.cancel()
        orphanDirectPlaybackStopWork = nil
        orphanDirectPlaybackStopToken = UUID()
    }

    // MARK: - Shared Async Frame Reader

    /// Reads the connection through its secure channel (decrypting here, off the main thread), then hands the
    /// handshake events and the app frames to the main thread in order.
    private nonisolated func receiveLoop(on conn: NWConnection, channel: CompanionSecureChannel, isMacClient: Bool, peerID: String?) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 131_072) { [weak self] content, _, isComplete, error in
            var items: [CompanionSecureChannel.Item] = []
            if let content, !content.isEmpty {
                items = channel.ingest(content)
            }
            let failed = items.contains { if case .event(.closed) = $0 { return true } else { return false } }
            let finished = isComplete || error != nil || failed
            if finished { conn.cancel() }
            guard !items.isEmpty else {
                if !finished { self?.receiveLoop(on: conn, channel: channel, isMacClient: isMacClient, peerID: peerID) }
                return
            }
            // DispatchQueue.main keeps batches in arrival order (separate Tasks are not guaranteed FIFO).
            DispatchQueue.main.async { [weak self, items] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if isMacClient {
                        guard self.clientConnection === conn else { return }
                    } else if let peerID {
                        guard self.peerConnections[peerID] === conn || self.pendingPeers[peerID]?.connection === conn else { return }
                    }
                    for item in items {
                        switch item {
                        case .event(let event):
                            if isMacClient {
                                self.handleReceiverChannelEvent(event, conn: conn)
                            } else if let peerID {
                                self.handlePhoneChannelEvent(event, peerID: peerID)
                            }
                        case .frame(let frame):
                            // The channel gives frames only once the link is trusted.
                            self.handleIncomingFrame(frame, isMacClient: isMacClient, peerID: peerID)
                        }
                    }
                }
                guard !finished else { return }
                // Backpressure: read the next piece only after this batch's disk writes are done.
                CompanionSyncService.receiveIOQueue.async { [weak self] in
                    self?.receiveLoop(on: conn, channel: channel, isMacClient: isMacClient, peerID: peerID)
                }
            }
        }
    }

    private func handleIncomingFrame(_ frame: CompanionWireFrame, isMacClient: Bool, peerID: String?) {
        let now = Date().timeIntervalSince1970
        if isMacClient {
            lastServerActivityEpoch = now
        } else if let peerID, peerConnections[peerID] != nil {
            peerLastActivityEpoch[peerID] = now
        }
        switch frame {
        case .audioChunk(let streamID, let data):
            if isMacClient {
                appendIncomingAudioChunk(streamID: streamID, data: data)
            }
        case .message(let msg):
            handleIncomingMessage(msg, isMacClient: isMacClient, peerID: peerID)
        }
    }

    private func handleIncomingMessage(_ message: CompanionWireMessage, isMacClient: Bool, peerID: String?) {
        if isMacClient {
            switch message {
            case .clockPing(let pingID, let senderEpoch):
                sendToMacPeer(.clockPong(id: pingID, senderEpoch: senderEpoch, receiverEpoch: Date().timeIntervalSince1970))

            case .snapshot(var incoming):
                let nowEpoch = Date().timeIntervalSince1970
                if let prev = remoteSnapshot, prev.trackHash == incoming.trackHash {
                    if incoming.artworkJPEG == nil {
                        incoming.artworkJPEG = prev.artworkJPEG
                    }
                    if incoming.lyrics == nil {
                        incoming.lyrics = prev.lyrics
                    }
                }
                if let player {
                    let action = Self.snapshotReconciliationAction(
                        isPlayingDirectRemote: player.isPlayingDirectRemote,
                        isReceivingDirectStream: isReceivingDirectStream,
                        localTrackHash: directRemoteTrackHash,
                        localIsPlaying: player.isPlaying,
                        snapshotTrackHash: incoming.trackHash,
                        snapshotIsDirectStream: incoming.isDirectHiResStream,
                        snapshotIsPlaying: incoming.isPlaying
                    )
                    switch action {
                    case .stopLocal:
                        directRemoteTrackHash = nil
                        cancelOrphanDirectPlaybackStopTimer()
                        player.stopDirectRemotePlayback()
                        BackgroundStandbyAudio.shared.setRemoteReceivingSessionActive(false)
                    case .pauseLocal:
                        player.pause()
                    case .none:
                        break
                    }
                }
                if let player, player.isPlayingDirectRemote, !isReceivingDirectStream,
                   directRemoteTrackHash == incoming.trackHash {
                    incoming.isPlaying = player.isPlaying
                    incoming.anchorPosition = player.position
                    incoming.anchorTimestamp = nowEpoch
                    let routeName = AudioSessionManager.routeName
                    let localSummary = player.status.summary.isEmpty
                        ? routeName
                        : "\(routeName) · \(player.status.summary)"
                    if incoming.isMultiRoom == true {
                        incoming.routeSummary = "Synced · \(self.myName) (\(AudioSessionManager.routeName))"
                    } else {
                        incoming.routeSummary = localSummary
                        incoming.activeDirectReceiverName = self.myName
                    }
                    incoming.isDirectHiResStream = true
                    incoming.isBitPerfect = player.status.isBitPerfect || player.status.isDoP
                } else {
                    incoming.anchorTimestamp = nowEpoch
                }
                if Self.shouldMutateRemoteSnapshot(previous: remoteSnapshot, next: incoming, at: nowEpoch) {
                    remoteSnapshot = incoming
                }
                refreshDecodedArtworkIfNeeded(for: incoming)

            case .clearNowPlaying:
                cancelOrphanDirectPlaybackStopTimer()
                if player?.isPlayingDirectRemote == true {
                    player?.stopDirectRemotePlayback()
                }
                directRemoteTrackHash = nil
                abortIncomingDirectTransfer()
                remoteSnapshot = nil
                remoteArtworkImage = nil
                cachedArtworkHash = nil
                cachedArtworkData = nil

            case .directStreamStart(let offer):
                beginIncomingDirectTransfer(offer)

            case .directStreamEnd(let streamID):
                finishIncomingDirectTransfer(streamID: streamID)

            case .directStreamAbort(let streamID):
                if incomingTransfer?.offer.streamID == streamID {
                    abortIncomingDirectTransfer()
                }

            case .directControl(let ctrl):
                guard let player else { return }
                switch ctrl {
                case .pause:
                    player.pause()
                    sendMacPlaybackState(from: player)
                case .resume:
                    player.resume()
                    sendMacPlaybackState(from: player)
                case .seek(let seconds):
                    player.seek(to: seconds)
                    sendMacPlaybackState(from: player)
                case .startSynced(let seconds, let localEpoch, let sid):
                    let receivingOther = incomingTransfer.map { $0.offer.streamID != player.directRemoteStreamID } ?? false
                    if Self.shouldIgnoreStartSynced(streamID: sid, loadedStreamID: player.directRemoteStreamID,
                                                    isReceivingNewFile: receivingOther) {
                        // Not for the song loaded here (a new file is still arriving): never restart the old song.
                        companionConnectLog.info("start ignored: not for the loaded stream")
                        break
                    }
                    let adopted = adoptedStreamID != nil && (sid == nil || sid == adoptedStreamID)
                    adoptedStreamID = nil
                    player.startDirectSynced(at: seconds, localEpoch: localEpoch,
                                             keepIfWithin: adopted ? Self.adoptToleranceSeconds : nil)
                case .stop:
                    companionConnectLog.info("stop: iPhone sent stop")
                    cancelOrphanDirectPlaybackStopTimer()
                    pendingFinishedStreamID = nil
                    adoptedStreamID = nil
                    directRemoteTrackHash = nil
                    abortIncomingDirectTransfer()
                    player.stopDirectRemotePlayback()
                    BackgroundStandbyAudio.shared.setRemoteReceivingSessionActive(false)
                }

            case .hello, .helloPeer, .clockPong, .directStreamReady, .command, .directStreamSkipUpload, .macPlaybackState, .peerRouteInfo:
                break
            }
        } else {
            // iPhone Sender side handling messages from Receivers (Mac / iPad)
            guard let peerID else { return }
            switch message {
            case .hello(let name):
                let guessedKind: CompanionDeviceKind = name.localizedCaseInsensitiveContains("ipad") ? .ipad : .mac
                peerInfoByID[peerID] = CompanionPeerInfo(id: peerID, name: name, kind: guessedKind)
                refreshConnectedReceivers()
                if let player {
                    broadcastCurrentState(from: player)
                }

            case .helloPeer(let name, let kind, let receiverID):
                let key = Self.receiverStableKey(receiverID: receiverID, name: name, kind: kind)
                stableKeyByPeerID[peerID] = key
                // The same device on a new connection: the old one is dead or about to be. Close it, so the list
                // has one entry, and (if it was in the group) the device is remembered for the rejoin below.
                for (otherID, otherKey) in stableKeyByPeerID where otherID != peerID && otherKey == key {
                    if let oldConn = peerConnections[otherID] {
                        handlePeerDisconnected(peerID: otherID, expectedConnection: oldConn, reason: "replaced by new connection")
                        oldConn.cancel()
                    } else {
                        stableKeyByPeerID.removeValue(forKey: otherID)
                    }
                }
                peerInfoByID[peerID] = CompanionPeerInfo(id: peerID, name: name, kind: kind)
                refreshConnectedReceivers()
                if let player {
                    broadcastCurrentState(from: player)
                }
                rejoinIfDropped(peerID: peerID, key: key)

            case .clockPong(let pongID, let senderEpoch, let receiverEpoch):
                guard pongID != Self.livenessPingID else { break }
                let t3 = Date().timeIntervalSince1970
                let rtt = max(0, t3 - senderEpoch)
                let measuredOffset = receiverEpoch - (senderEpoch + rtt / 2.0)
                var samples = peerClockSamples[peerID] ?? []
                samples.append((offset: measuredOffset, rtt: rtt))
                if samples.count > 8 {
                    samples = Array(samples.suffix(8))
                }
                peerClockSamples[peerID] = samples
                if let best = Self.selectBestClockOffset(samples: samples) {
                    peerClockOffsets[peerID] = best
                    let ms = max(1, Int((best.bestRTT * 1000.0).rounded()))
                    if peerRTTMillisecondsByID[peerID] != ms {
                        peerRTTMillisecondsByID[peerID] = ms
                    }
                }

            case .peerRouteInfo(let routeName, let isBluetooth):
                let existing = peerLiveStatusByID[peerID]
                let updatedSummary: String
                if let existing, existing.routeName == routeName, !existing.routeSummary.isEmpty {
                    updatedSummary = existing.routeSummary
                } else {
                    updatedSummary = routeName
                }
                peerLiveStatusByID[peerID] = CompanionPeerLiveStatus(
                    routeName: routeName,
                    routeSummary: updatedSummary,
                    outputRate: existing?.outputRate ?? 0,
                    isBitPerfect: existing?.isBitPerfect ?? false,
                    isDoP: existing?.isDoP ?? false,
                    isBluetooth: isBluetooth,
                    isPlaying: existing?.isPlaying ?? false
                )

            case .directStreamSkipUpload(let sid):
                if activeOutgoingStreamID == sid || joiningPeersByStreamID[sid] != nil {
                    skippedPeersByStreamID[sid, default: []].insert(peerID)
                }

            case .directStreamReady(let sid):
                // Clock samples taken while the file went to this receiver waited behind it on the way out
                // (a slow link: off by half that wait). Take fresh ones now the link is idle, then go on.
                peerClockSamples[peerID] = nil
                triggerClockBurst(for: [peerID])
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(300))
                    self?.handleDirectStreamReady(sid, from: peerID)
                }

            case .macPlaybackState(let state):
                let now = Date().timeIntervalSince1970
                let existingStatus = peerLiveStatusByID[peerID]
                let resolvedRouteName = state.routeName ?? existingStatus?.routeName ?? state.routeSummary
                let resolvedIsBluetooth = state.isBluetooth ?? existingStatus?.isBluetooth ?? false
                peerLiveStatusByID[peerID] = CompanionPeerLiveStatus(
                    routeName: resolvedRouteName,
                    routeSummary: state.routeSummary,
                    outputRate: state.outputRate,
                    isBitPerfect: state.isBitPerfect,
                    isDoP: state.isDoP,
                    isBluetooth: resolvedIsBluetooth,
                    isPlaying: state.isPlaying
                )
                if state.isPlaying, !activeDirectPeerIDs.contains(peerID) {
                    // Back after a drop, but no longer in the group (removed meanwhile, or Hi-Res Direct was
                    // turned off): it must not go on playing on its own.
                    companionConnectLog.notice("stop: receiver \(Self.shortID(peerID), privacy: .public) plays outside the group")
                    send(.directControl(.stop), to: peerID)
                }
                if activeDirectPeerIDs.contains(peerID) {
                    let offset = peerClockOffsets[peerID]?.offset ?? 0.0
                    let receiverEpoch = state.reportedAtEpoch ?? now
                    peerPlaybackAnchors[peerID] = PeerPlaybackAnchor(
                        streamID: state.streamID,
                        isPlaying: state.isPlaying,
                        position: state.position,
                        senderEpoch: receiverEpoch - offset
                    )
                }
                let otherPlayingRecently = peerPlaybackAnchors.contains {
                    $0.key != peerID
                        && activeDirectPeerIDs.contains($0.key)
                        && $0.value.isPlaying
                        && (now - $0.value.senderEpoch) < 3.0
                }
                // Ignore a peer that is no longer part of the stream, and the "paused" a receiver reports while it
                // waits at the synced-start barrier (it starts together with the others moments later).
                let waitingAtSyncBarrier = !state.isPlaying
                    && (syncBarrier?.streamID == state.streamID || lateSyncPeerIDs.contains(peerID))
                if activeDirectPeerIDs.contains(peerID),
                   !waitingAtSyncBarrier,
                   activeOutgoingStreamID == state.streamID || activeJoinStreamIDs.contains(state.streamID),
                   Self.shouldApplyPeerPlaybackState(
                       peerID: peerID,
                       primaryPeerID: activeDirectPeerID,
                       activePeerCount: activeDirectPeerIDs.count,
                       peerIsPlaying: state.isPlaying,
                       otherActivePeerIsPlayingRecently: otherPlayingRecently
                   ) {
                    player?.applyRemoteMacPlaybackState(state)
                }

            case .command(let cmd):
                guard let player else { return }
                switch cmd {
                case .togglePlayPause:
                    player.togglePlayPause()
                case .nextTrack:
                    player.next()
                case .previousTrack:
                    player.previous()
                case .seek(let seconds):
                    player.seek(to: seconds)
                case .toggleShuffle:
                    player.toggleShuffle()
                case .cycleRepeat:
                    player.cycleRepeat()
                case .enableDirectHiRes(let enabled):
                    if enabled {
                        player.setDirectMacOutput(true, targetPeerID: peerID)
                    } else if activeDirectPeerIDs.contains(peerID) || activeDirectPeerIDs.isEmpty {
                        player.setDirectMacOutput(false, targetPeerID: nil)
                    }
                case .joinDirectHiRes:
                    player.joinPeerToDirectOutput(peerID)
                case .leaveDirectHiRes:
                    player.leavePeerFromDirectOutput(peerID)
                case .resyncMultiRoom:
                    resyncAllDirectPeers()
                case .directTrackFinished(let sid):
                    if activeDirectPeerIDs.contains(peerID) {
                        player.handleRemoteDirectTrackFinished(streamID: sid)
                    }
                case .macSwitchedToLocal:
                    if activeDirectPeerIDs.contains(peerID) {
                        player.leavePeerFromDirectOutput(peerID, switchedToLocal: true)
                    }
                }

            case .clockPing(let pingID, let senderEpoch):
                // A receiver checks that the connection is alive (build 23+): answer with something small.
                send(.clockPong(id: pingID, senderEpoch: senderEpoch, receiverEpoch: Date().timeIntervalSince1970), to: peerID)

            case .snapshot, .clearNowPlaying, .directStreamStart, .directStreamEnd, .directStreamAbort, .directControl:
                break
            }
        }
    }

    private func refreshDecodedArtworkIfNeeded(for snapshot: CompanionNowPlayingSnapshot) {
        let artTag = "\(snapshot.trackHash)|\(snapshot.artworkJPEG?.count ?? 0)"
        guard artTag != cachedArtworkHash || snapshot.artworkJPEG != cachedArtworkData else { return }
        cachedArtworkHash = artTag
        cachedArtworkData = snapshot.artworkJPEG
        if let data = snapshot.artworkJPEG, let image = UIImage(data: data) {
            remoteArtworkImage = image
        } else {
            remoteArtworkImage = nil
        }
    }

    // MARK: - Receiver Direct Audio Storage (Mac / iPad)

    private func beginIncomingDirectTransfer(_ offer: CompanionDirectTrackOffer) {
        cancelOrphanDirectPlaybackStopTimer()
        abortIncomingDirectTransfer()
        // Back after a drop and still playing the offered song: keep playing, take the new stream's name.
        if let player, Self.receiverAdoptsOffer(
            isPlayingDirectRemote: player.isPlayingDirectRemote,
            isPlaying: player.isPlaying,
            localTrackHash: directRemoteTrackHash,
            offerTrackHash: offer.trackHash,
            hasCachedFile: cachedFilesByKey[offer.cacheKey] != nil
        ) {
            companionConnectLog.notice("rejoin: still playing the offered song, keeping it")
            pendingFinishedStreamID = nil
            sendToMacPeer(.directStreamSkipUpload(offer.streamID))
            isReceivingDirectStream = false
            directTransferProgress = 1.0
            directTransferLabel = ""
            player.adoptDirectRemoteStream(streamID: offer.streamID)
            if offer.paused {
                player.pause()
            } else {
                adoptedStreamID = offer.waitForSyncStart ? offer.streamID : nil
                sendMacPlaybackState(from: player)
                if offer.waitForSyncStart {
                    sendToMacPeer(.directStreamReady(offer.streamID))
                }
            }
            return
        }
        adoptedStreamID = nil
        pendingFinishedStreamID = nil
        let dir = Self.directCacheDirectory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            player?.errorMessage = "Couldn't prepare Hi-Res Connect cache on \(self.myName): \(error.localizedDescription)"
            return
        }
        // Only a music file of a size that fits: anything else is turned down before a byte is written.
        let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        if let refusal = Self.incomingOfferRefusal(fileExtension: offer.fileExtension, fileSize: offer.fileSize,
                                                    freeBytes: free) {
            companionConnectLog.notice("receive: offer refused (\(refusal, privacy: .public))")
            refuseIncomingOffer(offer.streamID, message: refusal == "space"
                ? "Not enough free space on \(self.myName) for this song."
                : "\(self.myName) can't receive this file.")
            return
        }
        BackgroundStandbyAudio.shared.setRemoteReceivingSessionActive(true)
        pruneDirectCacheDirectory(keepingCurrentFile: player?.current?.track.url.lastPathComponent)

        if let hit = cachedFilesByKey[offer.cacheKey] {
            let hitURL = dir.appendingPathComponent(hit.fileName)
            let attrs = try? FileManager.default.attributesOfItem(atPath: hitURL.path)
            let diskSize = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
            if diskSize == offer.fileSize && diskSize > 0 {
                sendToMacPeer(.directStreamSkipUpload(offer.streamID))
                isReceivingDirectStream = false
                directTransferProgress = 1.0
                directTransferLabel = ""
                startDirectRemotePlayback(from: offer, fileName: hit.fileName)
                return
            }
            cachedFilesByKey.removeValue(forKey: offer.cacheKey)
        }

        let safeExt = offer.fileExtension.lowercased()
        let fileName = "\(cacheFilePrefix)\(offer.streamID.uuidString).\(safeExt)"
        let fileURL = dir.appendingPathComponent(fileName)
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        do {
            let handle = try FileHandle(forWritingTo: fileURL)
            incomingTransfer = IncomingDirectTransfer(offer: offer, fileName: fileName, fileURL: fileURL, handle: handle)
            isReceivingDirectStream = true
            directTransferProgress = 0
            directTransferLabel = "Receiving \(offer.qualityLabel)…"
        } catch {
            if player?.isPlayingDirectRemote != true {
                BackgroundStandbyAudio.shared.setRemoteReceivingSessionActive(false)
            }
            player?.errorMessage = "Couldn't open Hi-Res stream buffer on \(self.myName): \(error.localizedDescription)"
        }
    }

    /// Space kept free when a song is received.
    nonisolated static let receiveFreeSpaceMarginBytes: Int64 = 256 * 1024 * 1024

    /// Why an offered file is not taken ("type", "size", "space"), or nil to take it: a known music extension of
    /// letters and digits only, a size above 0 that leaves the margin free.
    nonisolated static func incomingOfferRefusal(fileExtension: String, fileSize: Int64, freeBytes: Int64?) -> String? {
        let ext = fileExtension.lowercased()
        guard !ext.isEmpty, ext.count <= 8,
              ext.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) }),
              LibraryStore.supportedExtensions.contains(ext) else { return "type" }
        guard fileSize > 0 else { return "size" }
        if let freeBytes, fileSize > freeBytes - receiveFreeSpaceMarginBytes { return "space" }
        return nil
    }

    /// Turns an offer down: the iPhone stops sending and takes this device out of the group.
    private func refuseIncomingOffer(_ streamID: UUID, message: String) {
        sendToMacPeer(.directStreamSkipUpload(streamID))
        sendRemoteCommand(.leaveDirectHiRes)
        if player?.isPlayingDirectRemote != true {
            BackgroundStandbyAudio.shared.setRemoteReceivingSessionActive(false)
        }
        player?.errorMessage = message
    }

    /// One serial queue for the receiver's file writes, so the main thread never waits on the disk.
    nonisolated static let receiveIOQueue = DispatchQueue(label: "HiResConnect.receiveIO", qos: .userInitiated)

    private func appendIncomingAudioChunk(streamID: UUID, data: Data) {
        guard var transfer = incomingTransfer, transfer.offer.streamID == streamID else { return }
        // Never more than the offer said: the partial file goes, and the iPhone stops sending.
        guard transfer.bytesWritten + Int64(data.count) <= transfer.offer.fileSize else {
            companionConnectLog.notice("receive: more bytes than offered, file dropped")
            abortIncomingDirectTransfer()
            refuseIncomingOffer(streamID, message: "The Hi-Res file from the iPhone was larger than announced, so it was not kept.")
            return
        }
        let handle = transfer.handle
        Self.receiveIOQueue.async { [weak self] in
            do {
                try handle.write(contentsOf: data)
            } catch {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.incomingTransfer?.offer.streamID == streamID else { return }
                        self.abortIncomingDirectTransfer()
                        self.player?.errorMessage = "Failed receiving Hi-Res stream chunk on \(self.myName): \(error.localizedDescription)"
                    }
                }
            }
        }
        transfer.bytesWritten += Int64(data.count)
        incomingTransfer = transfer
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastProgressReportTime >= 0.10 || transfer.bytesWritten >= transfer.offer.fileSize {
            lastProgressReportTime = now
            if transfer.offer.fileSize > 0 {
                directTransferProgress = min(1.0, Double(transfer.bytesWritten) / Double(transfer.offer.fileSize))
            }
        }
    }

    /// True when the file on disk has every byte the sender offered (or, if the offer had no size, every byte received).
    nonisolated static func receivedFileIsComplete(at url: URL, offeredSize: Int64, receivedSize: Int64) -> Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let diskSize = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
        return diskSize > 0 && diskSize == (offeredSize > 0 ? offeredSize : receivedSize)
    }

    private func finishIncomingDirectTransfer(streamID: UUID) {
        guard let transfer = incomingTransfer, transfer.offer.streamID == streamID else { return }
        incomingTransfer = nil
        let handle = transfer.handle
        let generation = incomingOfferGeneration
        // Flush and close after the queued writes, off the main thread, then start playback.
        Self.receiveIOQueue.async { [weak self] in
            try? handle.synchronize()
            try? handle.close()
            // A write that failed on the last chunks (disk full) shows up here as a short file.
            let isComplete = Self.receivedFileIsComplete(
                at: transfer.fileURL,
                offeredSize: transfer.offer.fileSize,
                receivedSize: transfer.bytesWritten
            )
            if !isComplete { try? FileManager.default.removeItem(at: transfer.fileURL) }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard isComplete else {
                        guard self.incomingOfferGeneration == generation else { return }
                        self.abortIncomingDirectTransfer()
                        self.player?.errorMessage = "The Hi-Res file didn't arrive completely on \(self.myName). Check its free space, then play the track again."
                        return
                    }
                    self.cachedFilesByKey[transfer.offer.cacheKey] = (transfer.fileName, transfer.bytesWritten)
                    // Stopped, or a newer track started arriving meanwhile: keep this file cached but don't play it.
                    guard self.incomingOfferGeneration == generation else { return }
                    self.isReceivingDirectStream = false
                    self.directTransferProgress = 1.0
                    self.directTransferLabel = ""
                    self.startDirectRemotePlayback(from: transfer.offer, fileName: transfer.fileName)
                }
            }
        }
    }

    private func startDirectRemotePlayback(from offer: CompanionDirectTrackOffer, fileName: String) {
        directRemoteTrackHash = offer.trackHash
        let track = makeDirectTrack(from: offer, fileName: fileName)
        let sid = offer.streamID
        let shouldSyncStart = offer.waitForSyncStart
        var readyCallback: (@Sendable () -> Void)? = nil
        if shouldSyncStart {
            readyCallback = { [weak self] in
                let _: Task<Void, Never> = Task { @MainActor in
                    guard let self else { return }
                    self.sendToMacPeer(.directStreamReady(sid))
                }
            }
        }
        player?.playDirectRemoteTrack(
            track,
            streamID: sid,
            startAt: offer.startPosition,
            paused: shouldSyncStart ? true : offer.paused,
            keepEngineRunning: shouldSyncStart,
            dsdGainDB: offer.dsdGainDB,
            onReady: readyCallback
        )
    }

    private func abortIncomingDirectTransfer() {
        incomingOfferGeneration += 1
        if let transfer = incomingTransfer {
            let handle = transfer.handle
            let url = transfer.fileURL
            // After any writes still queued for this file.
            Self.receiveIOQueue.async {
                try? handle.close()
                try? FileManager.default.removeItem(at: url)
            }
            incomingTransfer = nil
        }
        isReceivingDirectStream = false
        directTransferProgress = 0
        directTransferLabel = ""
        if player?.isPlayingDirectRemote != true {
            BackgroundStandbyAudio.shared.setRemoteReceivingSessionActive(false)
        }
    }

    private func makeDirectTrack(from offer: CompanionDirectTrackOffer, fileName: String) -> Track {
        Track(
            relativePath: "\(Track.directStreamPrefix)\(fileName)",
            fileSize: offer.fileSize,
            modified: Date(),
            title: offer.title,
            artist: offer.artist,
            album: offer.album,
            duration: offer.duration,
            sampleRate: offer.sampleRate,
            bitDepth: offer.bitDepth,
            channels: offer.channels,
            formatName: offer.formatName,
            cueStart: offer.cueStart,
            cueEnd: offer.cueEnd
        )
    }

    private func pruneDirectCacheDirectory(keepingCurrentFile activeName: String?) {
        let dir = Self.directCacheDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let prefix = cacheFilePrefix
        let sorted = entries.filter { $0.lastPathComponent.hasPrefix(prefix) }.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for (idx, url) in sorted.enumerated() where idx >= 2 && url.lastPathComponent != activeName {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

// MARK: - Build 31: Hi-Res Connect pairing and encryption

/// Hi-Res Connect's protocol constants. Every hash, key and signature is made with its own label, so a value made
/// for one purpose can never be taken for another, and a later protocol version can never be mixed with this one.
enum HiResSecure {
    static let version: UInt8 = 1
    static let magic: [UInt8] = Array("HRC".utf8)
    static let label = "Apex Hi-Res Connect v1"
    static let commitmentLabel = label + " commitment"
    static let transcriptLabel = label + " transcript"
    static let keyInitiatorLabel = label + " key initiator to responder"
    static let keyResponderLabel = label + " key responder to initiator"
    static let identityInitiatorLabel = label + " identity initiator"
    static let identityResponderLabel = label + " identity responder"
    static let codeLabel = label + " pairing code"
    static let fingerprintLabel = label + " fingerprint"

    /// Plain handshake messages (37 and 69 bytes); anything bigger before the keys is refused.
    static let maxHandshakeBody = 256
    /// Sealed messages before the link is trusted (identity, verdict, confirm).
    static let maxControlBody = 8_192
    /// Sealed app messages: the old 4 MB frame limit plus the 16-byte tag.
    static let maxRecordBody = 4_000_016
    /// Time for the handshake, from the connection being up to the link being trusted (or a code shown).
    static let handshakeSeconds: Double = 10
    /// Time both people have to compare the code and confirm.
    static let pairingSeconds: Double = 60
    /// iPhone: connections still in their handshake at once; more are closed straight away.
    static let maxPendingConnections = 8
    /// iPhone: connections from older apps held open (quiet) at once, and for how long.
    static let maxHeldOldConnections = 4
    static let oldPeerHoldSeconds: Double = 60

    /// Bonjour TXT keys: the identity's fingerprint, and the protocol version (missing = Build 30 or older).
    static let txtFingerprintKey = "fp"
    static let txtVersionKey = "hrc"

    /// 16 hex digits naming an identity key (what the iPhone shows in Bonjour, and how a device is listed).
    static func fingerprint(of publicKey: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(fingerprintLabel.utf8))
        hasher.update(data: publicKey)
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func commitment(ephemeral: Data, nonce: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data(commitmentLabel.utf8))
        hasher.update(data: ephemeral)
        hasher.update(data: nonce)
        return Data(hasher.finalize())
    }

    static func transcriptHash(m1: Data, m2: Data, m3: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data(transcriptLabel.utf8))
        for message in [m1, m2, m3] {
            var length = UInt32(message.count).bigEndian
            hasher.update(data: Data(bytes: &length, count: 4))
            hasher.update(data: message)
        }
        return Data(hasher.finalize())
    }

    /// The 6 digits both screens show: from the handshake (M1–M3) only, so a device in the middle (which has to run
    /// two handshakes of its own) gets different codes on the two sides, and can't steer them: the commitment fixes
    /// its share before it sees the other side's.
    /// Never add the identity keys (or anything else sent after M3) here: a device in the middle could then try
    /// about a million new keys until both screens show the same digits. The identities are bound to the same
    /// handshake by their signatures instead.
    static func pairingCode(transcript: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(codeLabel.utf8))
        hasher.update(data: transcript)
        let value = hasher.finalize().prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return String(format: "%06d", Int(value % 1_000_000))
    }

    /// What an identity signature covers: its role, the handshake, the key and every field sent with it.
    static func identitySignedData(label: String, transcript: Data, publicKey: Data, name: String,
                                   kind: CompanionDeviceKind, receiverID: String?, choice: String) -> Data {
        var data = Data(label.utf8)
        data.append(0)
        data.append(transcript)
        data.append(publicKey)
        for field in [name, kind.rawValue, receiverID ?? "", choice] {
            let bytes = Data(field.utf8)
            var length = UInt16(min(bytes.count, Int(UInt16.max))).bigEndian
            data.append(Data(bytes: &length, count: 2))
            data.append(bytes.prefix(Int(UInt16.max)))
        }
        return data
    }

    /// One direction's key, from the X25519 secret with the handshake as salt.
    static func directionKey(_ secret: SharedSecret, transcript: Data, label: String) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: Data(label.utf8), outputByteCount: 32)
    }

    /// 12-byte nonce: 4 zero bytes and the 8-byte counter. Each direction has its own key, so the same
    /// counter in the two directions never meets the same key.
    static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var be = counter.bigEndian
        var bytes = Data(count: 4)
        bytes.append(Data(bytes: &be, count: 8))
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    static func handshakeBody(type: UInt8, payload: Data) -> Data {
        var body = Data(magic)
        body.append(version)
        body.append(type)
        body.append(payload)
        return body
    }

    static func frame(_ body: Data) -> Data {
        var length = UInt32(body.count).bigEndian
        var frame = Data(capacity: 4 + body.count)
        frame.append(Data(bytes: &length, count: 4))
        frame.append(body)
        return frame
    }
}

/// A device that may connect without asking: its identity key, and what it said it was when it was paired.
struct CompanionTrustedDevice: Codable, Equatable, Identifiable, Sendable {
    var publicKey: Data
    var name: String
    var kind: CompanionDeviceKind
    var receiverID: String?
    var pairedAt: Date

    var id: String { fingerprint }
    var fingerprint: String { HiResSecure.fingerprint(of: publicKey) }

    var symbolName: String {
        switch kind {
        case .mac: return "desktopcomputer"
        case .ipad: return "ipad"
        case .iphone: return "iphone"
        }
    }
}

/// This device's long-term identity (an Ed25519 key) and the devices it trusts. Kept in a private folder in
/// Application Support, readable after the first unlock, left out of iCloud and computer backups and out of the
/// app's own .hiresbackup (which only takes the stores it names). Settings' reset does not touch it.
final class CompanionTrustStore: @unchecked Sendable {
    enum Problem: Error { case unavailable }

    static let shared = CompanionTrustStore(directory: defaultDirectory)

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hi-Res Connect Keys", isDirectory: true)
    }

    let directory: URL
    private let lock = NSLock()
    private var key: Curve25519.Signing.PrivateKey?
    private var devices: [CompanionTrustedDevice]?
    /// Build 32: files written before (Build 31) are made owner-only once, when the key is first read.
    private var permissionsChecked = false

    /// Owner only: the folder 0700, its files 0600.
    static let folderPermissions: Int16 = 0o700
    static let filePermissions: Int16 = 0o600

    private var keyURL: URL { directory.appendingPathComponent("identity.key") }
    private var devicesURL: URL { directory.appendingPathComponent("trusted-devices.json") }

    init(directory: URL) {
        self.directory = directory
    }

    /// This device's key: made once, then read. Throws when the file is there but can't be read yet (before
    /// the first unlock): a new key would lose every pairing, so the caller tries again later instead.
    func identityKey() throws -> Curve25519.Signing.PrivateKey {
        try lock.withLock {
            if let key { return key }
            let fm = FileManager.default
            if fm.fileExists(atPath: keyURL.path) {
                guard let raw = try? Data(contentsOf: keyURL) else { throw Problem.unavailable }
                if let loaded = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) {
                    key = loaded
                    restrictExistingFilesOnce()
                    return loaded
                }
                companionConnectLog.error("pairing: identity file unreadable, making a new identity")
            }
            let fresh = Curve25519.Signing.PrivateKey()
            try writePrivate(fresh.rawRepresentation, to: keyURL)
            key = fresh
            return fresh
        }
    }

    var identityPublicKey: Data? { (try? identityKey())?.publicKey.rawRepresentation }

    var fingerprint: String? { identityPublicKey.map(HiResSecure.fingerprint(of:)) }

    var trustedDevices: [CompanionTrustedDevice] {
        lock.withLock { loadedDevices().sorted { $0.pairedAt > $1.pairedAt } }
    }

    func isTrusted(_ publicKey: Data) -> Bool {
        lock.withLock { loadedDevices().contains { $0.publicKey == publicKey } }
    }

    func trustedDevice(fingerprint: String) -> CompanionTrustedDevice? {
        lock.withLock { loadedDevices().first { $0.fingerprint == fingerprint } }
    }

    /// Adds or renews one device (the same key replaces its old entry).
    func trust(_ device: CompanionTrustedDevice) {
        lock.withLock {
            var list = loadedDevices().filter { $0.publicKey != device.publicKey }
            list.append(device)
            devices = list
            saveDevices(list)
        }
    }

    func remove(fingerprint: String) {
        lock.withLock {
            let list = loadedDevices().filter { $0.fingerprint != fingerprint }
            devices = list
            saveDevices(list)
        }
    }

    /// Tests: forget every device and the identity (only for a store in a test folder).
    func eraseForTests() {
        lock.withLock {
            key = nil
            devices = nil
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func loadedDevices() -> [CompanionTrustedDevice] {
        if let devices { return devices }
        let list = (try? Data(contentsOf: devicesURL)).flatMap { try? JSONDecoder().decode([CompanionTrustedDevice].self, from: $0) } ?? []
        devices = list
        return list
    }

    private func saveDevices(_ list: [CompanionTrustedDevice]) {
        do {
            try writePrivate(try JSONEncoder().encode(list), to: devicesURL)
        } catch {
            companionConnectLog.error("pairing: couldn't save paired devices: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Only tightens what is there: a failure is logged and changes nothing else (the key is never replaced).
    private func restrictExistingFilesOnce() {
        guard !permissionsChecked else { return }
        permissionsChecked = true
        let fm = FileManager.default
        restrict(directory.path, to: Self.folderPermissions)
        for url in [keyURL, devicesURL] where fm.fileExists(atPath: url.path) {
            restrict(url.path, to: Self.filePermissions)
        }
    }

    private func restrict(_ path: String, to permissions: Int16) {
        do {
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: permissions)], ofItemAtPath: path)
        } catch {
            companionConnectLog.error("pairing: couldn't make a key file owner-only: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func writePrivate(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        restrict(directory.path, to: Self.folderPermissions)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // Mac: no data protection classes; the file is still only in the app's own container.
            try data.write(to: url, options: [.atomic])
        }
        // After the write: an atomic write makes a new file with the default permissions.
        restrict(url.path, to: Self.filePermissions)
        var file = url
        try? file.setResourceValues(values)
    }
}

/// One Hi-Res Connect link, secured. The receiver (Mac / iPad) starts; the iPhone answers.
///
/// 1. M1 (receiver): SHA-256 commitment to its ephemeral X25519 key and a random nonce.
/// 2. M2 (iPhone): its ephemeral key and nonce.
/// 3. M3 (receiver): its ephemeral key and nonce, which must match M1. The commitment keeps a device in the middle
///    from choosing its keys after seeing the other side's, so it can't make the two 6-digit codes agree.
/// 4. Both: X25519, then HKDF-SHA256 with the hash of M1–M3 as salt, one key per direction.
/// 5. Sealed from here (ChaChaPoly, a counter nonce per direction): each side sends its identity key, name, kind
///    (and receiver ID) with an Ed25519 signature over its role, the handshake hash and those fields.
/// 6. Known on both sides: the link is trusted at once. Pairing: both show the code (made from the hash of M1–M3
///    only, never from the identity keys of step 5), and the link is trusted only
///    when both people confirmed it. Until then no app message is sent or taken.
///
/// Every sealed record is opened with the next expected counter, so a changed, repeated, reordered or oversized
/// record fails and the connection is closed. Sealing and handing to the connection happen under one lock, so
/// the counter order is the order on the wire, whichever thread sends.
final class CompanionSecureChannel: @unchecked Sendable {
    enum Role: Sendable { case initiator, responder }
    enum Mode: String, Codable, Sendable { case reconnect, pair }
    /// The iPhone's answer to a receiver's identity.
    enum Verdict: String, Codable, Sendable {
        /// Known: the link is trusted.
        case accepted
        /// Both screens show the code now.
        case pairing
        /// Not paired (any more).
        case unknown
        /// Pairing asked for, but Hi-Res Connect is not open on the iPhone.
        case notOpen
        /// Another pairing is going on.
        case busy
    }

    struct PeerIdentity: Equatable, Sendable {
        var publicKey: Data
        var name: String
        var kind: CompanionDeviceKind
        var receiverID: String?
        var fingerprint: String { HiResSecure.fingerprint(of: publicKey) }
    }

    enum Event: Equatable, Sendable {
        /// The other side speaks the old plain protocol (Build 30 or older). Its name, when it said hello.
        case oldPeer(name: String?)
        /// iPhone: a receiver proved its identity; answer with `sendVerdict`.
        case peerIdentified(PeerIdentity, mode: Mode)
        /// Both: show this code and ask.
        case pairingCode(String, PeerIdentity)
        /// The other person confirmed the code (this side still has to).
        case peerConfirmedPairing
        /// The link is trusted; `newlyPaired`: store the device as trusted.
        case established(PeerIdentity, newlyPaired: Bool)
        /// Receiver: the iPhone said no.
        case refused(Verdict)
        /// The other side declined the pairing.
        case declined
        /// Something was wrong or the handshake ended: the caller closes the connection.
        case closed(reason: String)
    }

    enum Item: Equatable, Sendable {
        case event(Event)
        case frame(CompanionWireFrame)
    }

    private enum Control: Codable {
        case identity(IdentityPayload)
        case ready
        case pairConfirm
        case pairDecline
    }

    private struct IdentityPayload: Codable {
        var publicKey: Data
        var name: String
        var kind: CompanionDeviceKind
        var receiverID: String?
        /// Initiator: the mode it asks for. Responder: its verdict.
        var choice: String
        var signature: Data
    }

    private static let controlTag: UInt8 = 0x05

    private enum Phase: Equatable {
        case idle, awaitingM1, awaitingM2, awaitingM3, awaitingIdentity, deciding, awaitingVerdict, awaitingReady
        case pairing, established, oldPeer, closed
    }

    let role: Role
    let mode: Mode
    private let identity: Curve25519.Signing.PrivateKey
    private let localName: String
    private let localKind: CompanionDeviceKind
    private let localReceiverID: String?
    /// Initiator: the iPhone's key must be this one (the trusted iPhone it chose by fingerprint), when given.
    private let expectedPeerKey: Data?
    private let isTrusted: @Sendable (Data) -> Bool
    private let transport: @Sendable (Data, @escaping @Sendable (Error?) -> Void) -> Void

    private let lock = NSLock()
    private var phase: Phase
    private var buffer = Data()
    private var ephemeral = Curve25519.KeyAgreement.PrivateKey()
    private let localNonce: Data
    private var m1 = Data()
    private var m2 = Data()
    private var peerCommitment = Data()
    private var transcript = Data()
    private var sendKey: SymmetricKey?
    private var receiveKey: SymmetricKey?
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0
    private var peer: PeerIdentity?
    private var code: String?
    private var localConfirmed = false
    private var peerConfirmed = false
    private var completionReported = false
    /// Tests: this side's next identity signature is sent with one byte changed.
    var corruptSignatureForTests = false
    /// Tests: sealing fails as if the key were gone, to check that a send still gets its one answer.
    var failSealingForTests = false

    /// Why a sealed send did not go out.
    enum SendProblem: Error { case noKey, sealFailed }

    init(role: Role, mode: Mode = .reconnect, identity: Curve25519.Signing.PrivateKey, name: String, kind: CompanionDeviceKind,
         receiverID: String?, expectedPeerKey: Data? = nil, isTrusted: @escaping @Sendable (Data) -> Bool,
         transport: @escaping @Sendable (Data, @escaping @Sendable (Error?) -> Void) -> Void) {
        self.role = role
        self.mode = mode
        self.identity = identity
        self.localName = String(name.prefix(80))
        self.localKind = kind
        self.localReceiverID = receiverID
        self.expectedPeerKey = expectedPeerKey
        self.isTrusted = isTrusted
        self.transport = transport
        self.localNonce = Self.randomBytes(32)
        self.phase = role == .responder ? .awaitingM1 : .idle
    }

    var isEstablished: Bool { lock.withLock { phase == .established } }
    var isOldPeer: Bool { lock.withLock { phase == .oldPeer } }
    var peerIdentity: PeerIdentity? { lock.withLock { peer } }
    var pairingCode: String? { lock.withLock { code } }

    /// Initiator: sends M1 (once the connection is up).
    func start() {
        lock.withLock {
            guard role == .initiator, phase == .idle else { return }
            let commitment = HiResSecure.commitment(ephemeral: ephemeral.publicKey.rawRepresentation, nonce: localNonce)
            m1 = HiResSecure.handshakeBody(type: 1, payload: commitment)
            phase = .awaitingM2
            sendPlain(m1)
        }
    }

    /// Bytes from the connection, in order, from one receive loop at a time. Returns what they held: handshake
    /// events and, once trusted, app frames, in order. After a `.closed` event nothing more is taken.
    func ingest(_ data: Data) -> [Item] {
        lock.withLock {
            var items: [Item] = []
            guard phase != .closed else { return items }
            if phase == .oldPeer { return items }   // held quietly; nothing is read from it
            buffer.append(data)
            while phase != .closed && phase != .oldPeer {
                if phase == .awaitingM1 || phase == .awaitingM2 || phase == .idle, let old = detectOldPeer() {
                    phase = .oldPeer
                    buffer.removeAll()
                    items.append(.event(.oldPeer(name: old)))
                    if role == .initiator { fail("older iPhone", into: &items) }
                    break
                }
                guard buffer.count >= 4 else { break }
                let length = Int(buffer.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
                let limit: Int
                switch phase {
                case .idle, .awaitingM1, .awaitingM2, .awaitingM3: limit = HiResSecure.maxHandshakeBody
                case .established: limit = HiResSecure.maxRecordBody
                default: limit = HiResSecure.maxControlBody
                }
                guard length > 0, length <= limit else {
                    fail("record size \(length) not allowed now", into: &items)
                    break
                }
                guard buffer.count >= 4 + length else { break }
                let header = Data(buffer.prefix(4))
                let body = Data(buffer[(buffer.startIndex + 4)..<(buffer.startIndex + 4 + length)])
                buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + 4 + length))
                handleRecord(body, header: header, into: &items)
            }
            return items
        }
    }

    /// iPhone: its answer to the receiver's identity. `.pairing` returns the code to show.
    @discardableResult
    func sendVerdict(_ verdict: Verdict) -> String? {
        lock.withLock {
            guard role == .responder, phase == .deciding, peer != nil else { return nil }
            sendIdentity(choice: verdict.rawValue)
            switch verdict {
            case .accepted:
                phase = .awaitingReady
                return nil
            case .pairing:
                phase = .pairing
                let pairing = HiResSecure.pairingCode(transcript: transcript)
                code = pairing
                return pairing
            case .unknown, .notOpen, .busy:
                phase = .closed
                return nil
            }
        }
    }

    /// This person confirmed the code. Returns the peer when the link is trusted now (the other one confirmed first).
    func confirmPairing() -> PeerIdentity? {
        lock.withLock {
            guard phase == .pairing, !localConfirmed else { return nil }
            localConfirmed = true
            sendControl(.pairConfirm)
            return completeIfBothConfirmed()
        }
    }

    func declinePairing() {
        lock.withLock {
            guard phase == .pairing else { return }
            sendControl(.pairDecline)
            phase = .closed
        }
    }

    /// Ends the channel: nothing more is sent or taken.
    func close() {
        lock.withLock { phase = .closed }
    }

    /// Seals one app message (a JSON body or an audio chunk body) and hands it to the connection, in the order
    /// of the calls. False (nothing sent) until the link is trusted.
    @discardableResult
    func sendApp(_ body: Data, completion: @escaping @Sendable (Error?) -> Void = { _ in }) -> Bool {
        lock.withLock {
            guard phase == .established else { return false }
            sealAndSend(body, completion: completion)
            return true
        }
    }

    // MARK: Internals (under `lock`)

    private static func randomBytes(_ count: Int) -> Data {
        Data(SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Array($0) })
    }

    /// A first frame that is JSON is an older app (Build 30 or before). Its hello's name, if it is all there.
    private func detectOldPeer() -> String?? {
        guard buffer.count >= 5, buffer[buffer.startIndex + 4] == UInt8(ascii: "{") else { return nil }
        let length = Int(buffer.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard length > 0, length <= 4_096, buffer.count >= 4 + length else { return .some(nil) }
        let json = buffer[(buffer.startIndex + 4)..<(buffer.startIndex + 4 + length)]
        if case .helloPeer(let name, _, _)? = try? JSONDecoder().decode(CompanionWireMessage.self, from: Data(json)) {
            return .some(String(name.prefix(40)))
        }
        if case .hello(let name)? = try? JSONDecoder().decode(CompanionWireMessage.self, from: Data(json)) {
            return .some(String(name.prefix(40)))
        }
        return .some(nil)
    }

    private func fail(_ reason: String, into items: inout [Item]) {
        phase = .closed
        buffer.removeAll()
        items.append(.event(.closed(reason: reason)))
    }

    private func sendPlain(_ body: Data) {
        transport(HiResSecure.frame(body)) { _ in }
    }

    /// Build 32: `completion` is called exactly once on every path, also when nothing could be sent, so a sender
    /// waiting for it (the upload's back-pressure) never hangs.
    private func sealAndSend(_ plaintext: Data, completion: @escaping @Sendable (Error?) -> Void = { _ in }) {
        guard !failSealingForTests, let sendKey else { return completion(SendProblem.noKey) }
        let length = UInt32(plaintext.count + 16)
        var lengthBE = length.bigEndian
        let header = Data(bytes: &lengthBE, count: 4)
        guard let box = try? ChaChaPoly.seal(plaintext, using: sendKey, nonce: HiResSecure.nonce(sendCounter),
                                             authenticating: header) else { return completion(SendProblem.sealFailed) }
        sendCounter += 1
        var frame = Data(capacity: 4 + Int(length))
        frame.append(header)
        frame.append(box.ciphertext)
        frame.append(box.tag)
        transport(frame, completion)
    }

    private func sendControl(_ control: Control) {
        guard let json = try? JSONEncoder().encode(control) else { return }
        var body = Data([Self.controlTag])
        body.append(json)
        sealAndSend(body)
    }

    private func sendIdentity(choice: String) {
        let label = role == .initiator ? HiResSecure.identityInitiatorLabel : HiResSecure.identityResponderLabel
        let publicKey = identity.publicKey.rawRepresentation
        let signed = HiResSecure.identitySignedData(label: label, transcript: transcript, publicKey: publicKey,
                                                    name: localName, kind: localKind, receiverID: localReceiverID,
                                                    choice: choice)
        guard var signature = try? identity.signature(for: signed) else { return }
        if corruptSignatureForTests, !signature.isEmpty { signature[signature.startIndex] ^= 0x01 }
        sendControl(.identity(IdentityPayload(publicKey: publicKey, name: localName, kind: localKind,
                                              receiverID: localReceiverID, choice: choice, signature: signature)))
    }

    private func handleRecord(_ body: Data, header: Data, into items: inout [Item]) {
        switch phase {
        case .awaitingM1:
            guard let payload = handshakePayload(body, type: 1, length: 32) else {
                return fail("not a Hi-Res Connect handshake", into: &items)
            }
            m1 = body
            peerCommitment = payload
            m2 = HiResSecure.handshakeBody(type: 2, payload: ephemeral.publicKey.rawRepresentation + localNonce)
            phase = .awaitingM3
            sendPlain(m2)
        case .awaitingM2:
            guard let payload = handshakePayload(body, type: 2, length: 64) else {
                return fail("not a Hi-Res Connect handshake", into: &items)
            }
            m2 = body
            let m3 = HiResSecure.handshakeBody(type: 3, payload: ephemeral.publicKey.rawRepresentation + localNonce)
            sendPlain(m3)
            guard deriveKeys(peerEphemeral: payload.prefix(32), m3: m3) else {
                return fail("bad key", into: &items)
            }
            phase = .awaitingVerdict
            sendIdentity(choice: mode.rawValue)
        case .awaitingM3:
            guard let payload = handshakePayload(body, type: 3, length: 64) else {
                return fail("not a Hi-Res Connect handshake", into: &items)
            }
            let peerEphemeral = Data(payload.prefix(32))
            let peerNonce = Data(payload.suffix(32))
            // The receiver's key must be the one it committed to before it saw the iPhone's.
            guard HiResSecure.commitment(ephemeral: peerEphemeral, nonce: peerNonce) == peerCommitment else {
                return fail("commitment does not match", into: &items)
            }
            guard deriveKeys(peerEphemeral: peerEphemeral, m3: body) else { return fail("bad key", into: &items) }
            phase = .awaitingIdentity
        default:
            guard let plain = open(body, header: header) else {
                return fail("record failed authentication (changed, repeated or out of order)", into: &items)
            }
            handleSealed(plain, into: &items)
        }
    }

    private func handshakePayload(_ body: Data, type: UInt8, length: Int) -> Data? {
        let head = HiResSecure.magic + [HiResSecure.version, type]
        guard body.count == head.count + length, Array(body.prefix(head.count)) == head else { return nil }
        return Data(body.dropFirst(head.count))
    }

    private func deriveKeys(peerEphemeral: Data, m3: Data) -> Bool {
        guard let peerKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerEphemeral),
              let secret = try? ephemeral.sharedSecretFromKeyAgreement(with: peerKey) else { return false }
        // A key from a small subgroup gives an all-zero secret: refuse it.
        guard secret.withUnsafeBytes({ $0.contains { $0 != 0 } }) else { return false }
        transcript = HiResSecure.transcriptHash(m1: m1, m2: m2, m3: m3)
        let toResponder = HiResSecure.directionKey(secret, transcript: transcript, label: HiResSecure.keyInitiatorLabel)
        let toInitiator = HiResSecure.directionKey(secret, transcript: transcript, label: HiResSecure.keyResponderLabel)
        sendKey = role == .initiator ? toResponder : toInitiator
        receiveKey = role == .initiator ? toInitiator : toResponder
        // The ephemeral private key is no longer needed.
        ephemeral = Curve25519.KeyAgreement.PrivateKey()
        return true
    }

    private func open(_ body: Data, header: Data) -> Data? {
        guard let receiveKey, body.count >= 16 else { return nil }
        guard let box = try? ChaChaPoly.SealedBox(nonce: HiResSecure.nonce(receiveCounter),
                                                  ciphertext: body.dropLast(16), tag: body.suffix(16)),
              let plain = try? ChaChaPoly.open(box, using: receiveKey, authenticating: header) else { return nil }
        receiveCounter += 1
        return plain
    }

    private func handleSealed(_ plain: Data, into items: inout [Item]) {
        if plain.first == Self.controlTag {
            guard let control = try? JSONDecoder().decode(Control.self, from: plain.dropFirst()) else {
                return fail("unreadable control message", into: &items)
            }
            handleControl(control, into: &items)
            return
        }
        guard phase == .established else { return fail("app message before the link is trusted", into: &items) }
        guard let frame = CompanionWireMessage.decodeBody(plain) else { return }
        items.append(.frame(frame))
    }

    private func handleControl(_ control: Control, into items: inout [Item]) {
        switch (control, phase) {
        case (.identity(let payload), .awaitingIdentity):
            guard let identity = verified(payload), let asked = Mode(rawValue: payload.choice) else {
                return fail("identity signature not valid", into: &items)
            }
            peer = identity
            phase = .deciding
            items.append(.event(.peerIdentified(identity, mode: asked)))
        case (.identity(let payload), .awaitingVerdict):
            guard let identity = verified(payload), let verdict = Verdict(rawValue: payload.choice) else {
                return fail("identity signature not valid", into: &items)
            }
            if let expectedPeerKey, identity.publicKey != expectedPeerKey {
                return fail("not the iPhone it claimed to be", into: &items)
            }
            peer = identity
            switch (verdict, mode) {
            case (.accepted, .reconnect):
                // Trusted on this side too, or the link is not used.
                guard isTrusted(identity.publicKey) else { return fail("iPhone not paired here", into: &items) }
                sendControl(.ready)
                phase = .established
                completionReported = true
                items.append(.event(.established(identity, newlyPaired: false)))
            case (.pairing, .pair):
                phase = .pairing
                let pairing = HiResSecure.pairingCode(transcript: transcript)
                code = pairing
                items.append(.event(.pairingCode(pairing, identity)))
            case (.unknown, _), (.notOpen, _), (.busy, _):
                items.append(.event(.refused(verdict)))
                fail("iPhone said \(verdict.rawValue)", into: &items)
            default:
                fail("unexpected answer \(verdict.rawValue)", into: &items)
            }
        case (.ready, .awaitingReady):
            guard let peer else { return fail("no peer", into: &items) }
            phase = .established
            completionReported = true
            items.append(.event(.established(peer, newlyPaired: false)))
        case (.pairConfirm, .pairing):
            guard !peerConfirmed else { return fail("confirmed twice", into: &items) }
            peerConfirmed = true
            if let peer = completeIfBothConfirmed() {
                items.append(.event(.established(peer, newlyPaired: true)))
            } else {
                items.append(.event(.peerConfirmedPairing))
            }
        case (.pairDecline, .pairing):
            items.append(.event(.declined))
            fail("pairing declined", into: &items)
        default:
            fail("message out of order", into: &items)
        }
    }

    /// Both confirmed: trusted now (reported once, whichever side confirmed last).
    private func completeIfBothConfirmed() -> PeerIdentity? {
        guard localConfirmed, peerConfirmed, !completionReported, let peer else { return nil }
        completionReported = true
        phase = .established
        return peer
    }

    private func verified(_ payload: IdentityPayload) -> PeerIdentity? {
        guard payload.name.utf8.count <= 400, (payload.receiverID?.utf8.count ?? 0) <= 200,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: payload.publicKey) else { return nil }
        // The other role's label: a device can't send back this side's own signed identity.
        let label = role == .initiator ? HiResSecure.identityResponderLabel : HiResSecure.identityInitiatorLabel
        let signed = HiResSecure.identitySignedData(label: label, transcript: transcript, publicKey: payload.publicKey,
                                                    name: payload.name, kind: payload.kind, receiverID: payload.receiverID,
                                                    choice: payload.choice)
        guard key.isValidSignature(payload.signature, for: signed) else { return nil }
        // A device paired with itself would let one key stand for both ends.
        guard payload.publicKey != identity.publicKey.rawRepresentation else { return nil }
        return PeerIdentity(publicKey: payload.publicKey, name: String(payload.name.prefix(80)), kind: payload.kind,
                            receiverID: payload.receiverID)
    }
}
