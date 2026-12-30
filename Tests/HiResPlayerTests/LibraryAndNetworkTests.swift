import AVFoundation
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Network
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import HiResPlayer

private final class MockLRCLIBProtocol: URLProtocol {
    static var handler: ((URL) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "lrclib.net"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let (status, data) = MockLRCLIBProtocol.handler?(url) ?? (404, Data())
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class LibraryAndNetworkTests: XCTestCase {
    func testMyanmarZawgyiUnicodeDetectionAndConversion() {
        XCTAssertTrue(Myanmar.canConvert)

        let cases: [(name: String, input: String, isZG: Bool, fixed: String?)] = [
            ("ZG Maung", "\u{1031}\u{1019}\u{102C}\u{1004}\u{1039}", true, "\u{1019}\u{1031}\u{102C}\u{1004}\u{103A}"),
            ("ZG Myanmar", "\u{107E}\u{1019}\u{1014}\u{1039}\u{1019}\u{102C}", true, "\u{1019}\u{103C}\u{1014}\u{103A}\u{1019}\u{102C}"),
            ("ZG Chit Tae", "\u{1001}\u{103A}\u{1005}\u{1039}\u{1010}\u{101A}\u{1039}", true, "\u{1001}\u{103B}\u{1005}\u{103A}\u{1010}\u{101A}\u{103A}"),
            ("ZG A-Chit", "\u{1021}\u{1001}\u{103A}\u{1005}\u{1039}", true, "\u{1021}\u{1001}\u{103B}\u{1005}\u{103A}"),
            ("ZG Kinzi", "\u{1021}\u{1002}\u{1064}\u{101C}\u{102D}\u{1015}\u{1039}", true, nil),
            ("UNI Maung", "\u{1019}\u{1031}\u{102C}\u{1004}\u{103A}", false, "\u{1019}\u{1031}\u{102C}\u{1004}\u{103A}"),
            ("UNI Myanmar", "\u{1019}\u{103C}\u{1014}\u{103A}\u{1019}\u{102C}", false, "\u{1019}\u{103C}\u{1014}\u{103A}\u{1019}\u{102C}"),
            ("UNI Mandalay", "\u{1019}\u{1014}\u{1039}\u{1010}\u{101C}\u{1031}\u{1038}", false, "\u{1019}\u{1014}\u{1039}\u{1010}\u{101C}\u{1031}\u{1038}"),
            ("UNI Buddha", "\u{1017}\u{102F}\u{1012}\u{1039}\u{1013}", false, "\u{1017}\u{102F}\u{1012}\u{1039}\u{1013}"),
            ("UNI English (kinzi)", "\u{1021}\u{1004}\u{103A}\u{1039}\u{1002}\u{101C}\u{102D}\u{1015}\u{103A}", false, "\u{1021}\u{1004}\u{103A}\u{1039}\u{1002}\u{101C}\u{102D}\u{1015}\u{103A}"),
            ("UNI Hla (103E)", "\u{101C}\u{103E}\u{1015}", false, "\u{101C}\u{103E}\u{1015}"),
        ]

        for entry in cases {
            XCTAssertEqual(Myanmar.isZawgyi(entry.input), entry.isZG, "isZawgyi mismatch for \(entry.name)")
            if let expected = entry.fixed {
                XCTAssertEqual(Myanmar.fixed(entry.input), expected, "fixed mismatch for \(entry.name)")
            }
        }
    }

    func testOnlineLyricsShortArtistGuardAndPlainCachePreservation() async {
        URLProtocol.registerClass(MockLRCLIBProtocol.self)
        defer {
            MockLRCLIBProtocol.handler = nil
            URLProtocol.unregisterClass(MockLRCLIBProtocol.self)
        }

        var trackAI = Track(
            relativePath: "__xctest_\(UUID().uuidString)__/AI - Story.flac",
            fileSize: 100,
            modified: Date(),
            duration: 270,
            sampleRate: 44_100,
            channels: 2,
            formatName: "FLAC"
        )
        trackAI.artist = "AI"
        trackAI.title = "Story"
        OnlineLyrics.forget(trackAI)
        defer { OnlineLyrics.forget(trackAI) }

        MockLRCLIBProtocol.handler = { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if url.path.hasSuffix("/get") { return (404, Data()) }
            let isBroadSearch = items.count == 1 && (items[0].name == "q" || items[0].name == "track_name")
            if isBroadSearch {
                let json = """
                [{"id":999,"trackName":"Story","artistName":"Aimer","duration":270,"instrumental":false,"syncedLyrics":"[00:10.00]Wrong artist","plainLyrics":"Wrong artist"}]
                """
                return (200, Data(json.utf8))
            }
            return (200, Data("[]".utf8))
        }
        let wrongResult = await OnlineLyrics.fetch(for: trackAI, syncedOnly: true)
        XCTAssertEqual(wrongResult, "")
        OnlineLyrics.forget(trackAI)

        MockLRCLIBProtocol.handler = { url in
            if url.path.hasSuffix("/get") {
                let json = """
                {"id":1001,"trackName":"Story","artistName":"AI","duration":270,"instrumental":false,"plainLyrics":"Preserved line 1\\nPreserved line 2","syncedLyrics":null}
                """
                return (200, Data(json.utf8))
            }
            return (200, Data("[]".utf8))
        }
        let fetchedWhenSyncedOnly = await OnlineLyrics.fetch(for: trackAI, syncedOnly: true)
        XCTAssertEqual(fetchedWhenSyncedOnly, "")
        XCTAssertEqual(OnlineLyrics.cached(for: trackAI, syncedOnly: true), "")
        XCTAssertEqual(OnlineLyrics.cached(for: trackAI, syncedOnly: false), "Preserved line 1\nPreserved line 2")
    }

    @MainActor
    func testWiFiTransferServerPathsTempCleanupAndTCPHalfClose() async throws {
        XCTAssertNil(WiFiTransferServer.safeRelativePath("../etc/passwd"))
        XCTAssertNil(WiFiTransferServer.safeRelativePath(".hidden/song.flac"))
        XCTAssertNil(WiFiTransferServer.safeRelativePath(""))
        XCTAssertEqual(WiFiTransferServer.safeRelativePath("Album/01 Song.flac"), "Album/01 Song.flac")

        let orphanURL = FileManager.default.temporaryDirectory.appendingPathComponent("wifi-xctest-orphan-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: orphanURL.path, contents: Data("stale".utf8))
        defer { try? FileManager.default.removeItem(at: orphanURL) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanURL.path))

        let server = WiFiTransferServer()
        server.start()
        defer { server.stop() }

        var runningAddress: String?
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if case .running(let address) = server.status {
                runningAddress = address
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let address = try XCTUnwrap(runningAddress, "Server did not enter .running state: \(server.status)")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanURL.path))

        let port = UInt16(URL(string: address)?.port ?? Int(WiFiTransferServer.preferredPort))
        let responseData = try await Task.detached(priority: .userInitiated) {
            try Self.fetchOverHalfCloseTCP(host: "127.0.0.1", port: port)
        }.value

        let separator = Data("\r\n\r\n".utf8)
        let split = try XCTUnwrap(responseData.range(of: separator))
        let header = String(decoding: responseData[..<split.lowerBound], as: UTF8.self)
        let body = responseData[split.upperBound...]
        XCTAssertTrue(header.contains("HTTP/1.1 200 OK"), "Unexpected HTTP header: \(header)")
        XCTAssertEqual(body.count, WiFiTransferPage.html.utf8.count)
    }

    private static func fetchOverHalfCloseTCP(host: String, port: UInt16) throws -> Data {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 4, tv_usec: 0)
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }

        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        let request = Array("GET / HTTP/1.1\r\nHost: \(host)\r\n\r\n".utf8)
        var sent = 0
        while sent < request.count {
            let n = request.withUnsafeBytes { ptr in
                Darwin.send(fd, ptr.baseAddress! + sent, request.count - sent, 0)
            }
            guard n > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            sent += n
        }
        Darwin.shutdown(fd, SHUT_WR)

        var collected = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 0 {
                collected.append(buf, count: n)
            } else if n == 0 {
                break
            } else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        return collected
    }
}

/// The receiver cache key must not change between app launches (String.hashValue does).
final class CompanionStableHashTests: XCTestCase {
    func testStableHashIsFNV1aAndRepeatable() {
        XCTAssertEqual(CompanionSyncService.stableHash(""), "cbf29ce484222325")
        XCTAssertEqual(CompanionSyncService.stableHash("a"), "af63dc4c8601ec8c")
        let path = "/var/mobile/Containers/Data/Application/X/Documents/Artist/Album/01 Track.flac"
        XCTAssertEqual(CompanionSyncService.stableHash(path), CompanionSyncService.stableHash(path))
        XCTAssertNotEqual(CompanionSyncService.stableHash(path), CompanionSyncService.stableHash(path + "x"))
    }
}

/// Build 14: a bad frame header must ask for the connection to close; multi-room comes from an explicit flag.
final class CompanionBuild14Tests: XCTestCase {
    func testCorruptHeaderIsReported() {
        var buffer = Data([0xFF, 0xFF, 0xFF, 0xFF, 0x01, 0x02])
        var corrupt = false
        let frames = CompanionWireMessage.extractWireFrames(from: &buffer, corrupt: &corrupt)
        XCTAssertTrue(frames.isEmpty)
        XCTAssertTrue(corrupt)
        XCTAssertTrue(buffer.isEmpty)
    }

    func testMultiRoomFlagWinsOverDeviceName() {
        var snap = CompanionNowPlayingSnapshot(
            deviceName: "iPhone", trackHash: "h", title: "t", artist: "a", album: "b",
            qualityLabel: "FLAC", routeSummary: "r", isPlaying: true, duration: 10,
            anchorPosition: 0, anchorTimestamp: 0, activeDirectReceiverName: "MacBook + DAC"
        )
        snap.isMultiRoomSynced = false
        XCTAssertFalse(snap.isMultiRoom)
        snap.isMultiRoomSynced = true
        XCTAssertTrue(snap.isMultiRoom)
        // Older sender (no flag): fall back to the joined-names test.
        snap.isMultiRoomSynced = nil
        snap.activeDirectReceiverName = "MacBook + iPad"
        XCTAssertTrue(snap.isMultiRoom)
    }

    func testSnapshotFromOlderAppStillDecodes() throws {
        let snap = CompanionNowPlayingSnapshot(
            deviceName: "iPhone", trackHash: "h", title: "t", artist: "a", album: "b",
            qualityLabel: "FLAC", routeSummary: "r", isPlaying: true, duration: 10,
            anchorPosition: 0, anchorTimestamp: 0
        )
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snap)) as! [String: Any]
        json.removeValue(forKey: "isMultiRoomSynced")
        let decoded = try JSONDecoder().decode(CompanionNowPlayingSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.isMultiRoomSynced)
    }
}

/// Build 15: a cut-off transfer must not be played or cached.
final class CompanionBuild15Tests: XCTestCase {
    func testReceivedFileMustMatchOfferedSize() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertFalse(CompanionSyncService.receivedFileIsComplete(at: url, offeredSize: 100, receivedSize: 100), "missing file")
        try Data(count: 100).write(to: url)
        XCTAssertTrue(CompanionSyncService.receivedFileIsComplete(at: url, offeredSize: 100, receivedSize: 100))
        XCTAssertFalse(CompanionSyncService.receivedFileIsComplete(at: url, offeredSize: 101, receivedSize: 101), "cut off")
        // No size in the offer: compare with what was received.
        XCTAssertTrue(CompanionSyncService.receivedFileIsComplete(at: url, offeredSize: 0, receivedSize: 100))
        XCTAssertFalse(CompanionSyncService.receivedFileIsComplete(at: url, offeredSize: 0, receivedSize: 120))
    }
}

/// Build 16: linked folders and single-file imports.
final class LinkedFolderAndImportTests: XCTestCase {
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("linked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp.appendingPathComponent("Album"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func testLyricsNextToSongInLinkedFolderAreFoundAndNotTreatedAsMissing() throws {
        let store = ExternalFolderStore.shared
        XCTAssertTrue(store.addFolder(temp))
        let entry = try XCTUnwrap(store.folders.last)
        defer { store.removeFolder(id: entry.id) }
        let root = "ext:\(entry.id.uuidString)"

        try Data("[00:01.00]mine".utf8).write(to: temp.appendingPathComponent("Album/song.LRC"))
        try Data("[00:01.00]top".utf8).write(to: temp.appendingPathComponent("Top.lrc"))
        let track = Track(relativePath: "\(root)/Album/Song.flac", fileSize: 1, modified: Date(), duration: 60,
                          sampleRate: 44_100, channels: 2, formatName: "FLAC")

        // Saving asks before replacing only when this finds the file already there.
        XCTAssertEqual(LyricsFiles.existing(for: track)?.lastPathComponent, "song.LRC")
        XCTAssertEqual(LyricsLoader.load(for: track)?.lines.first?.text, "mine")
        XCTAssertEqual(LyricsLoader.lrcFile(forAudioPath: "\(root)/Top.flac")?.lastPathComponent, "Top.lrc")
        XCTAssertNil(LyricsLoader.lrcFile(forAudioPath: "ext:\(UUID().uuidString)/Top.flac"), "unknown linked folder")

        XCTAssertEqual(store.linkedFolderName(forPath: root), temp.lastPathComponent)
        XCTAssertNil(store.linkedFolderName(forPath: "\(root)/Album"))
        XCTAssertTrue(store.activeRootURLs().contains { $0.id == entry.id })
    }

    func testSingleFileImportChecksTheType() throws {
        let name = "xctest-\(UUID().uuidString)"
        let bad = temp.appendingPathComponent("\(name).docx")
        let lyrics = temp.appendingPathComponent("\(name).lrc")
        try Data("x".utf8).write(to: bad)
        try Data("[00:01.00]x".utf8).write(to: lyrics)
        let imported = LibraryStore.musicRoot.appendingPathComponent(Importer.importedFilesFolder, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: imported.appendingPathComponent(lyrics.lastPathComponent)) }

        let result = Importer.importItems([bad, lyrics]) { _, _, _ in }
        XCTAssertEqual(result.copied, 0)
        XCTAssertEqual(result.unsupported, 1)
        XCTAssertEqual(result.extras, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: imported.appendingPathComponent(bad.lastPathComponent).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: imported.appendingPathComponent(lyrics.lastPathComponent).path))
    }
}

/// Build 16: a broken next song must not cut off the one playing.
final class BrokenNextTrackTests: XCTestCase {
    private struct Broken: Error {}

    /// Silence of a fixed length, or a source whose first read fails.
    private final class FakeSource: PCMSource {
        let format: AVAudioFormat
        let length: AVAudioFramePosition
        let isDoP = false
        let isResampled = false
        let isDSDConversion = false
        var nativeRate: Double { format.sampleRate }
        private let failsOnRead: Bool
        private var position: AVAudioFramePosition = 0

        init(rate: Double, channels: AVAudioChannelCount, seconds: Double, failsOnRead: Bool = false) {
            format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
            length = AVAudioFramePosition(rate * seconds)
            self.failsOnRead = failsOnRead
        }

        func read(into buffer: AVAudioPCMBuffer) throws {
            if failsOnRead { throw Broken() }
            let n = AVAudioFrameCount(max(0, min(AVAudioFramePosition(buffer.frameCapacity), length - position)))
            buffer.frameLength = n
            for c in 0..<Int(format.channelCount) {
                for i in 0..<Int(n) { buffer.floatChannelData![c][i] = 0 }
            }
            position += AVAudioFramePosition(n)
        }

        func seek(to frame: AVAudioFramePosition) throws { position = frame }
    }

    private func track(_ make: @escaping (Double, AVAudioChannelCount) throws -> PCMSource) -> UpcomingTrack {
        UpcomingTrack(token: UUID(), entryID: UUID(), desiredRate: 0, fallbackRate: 0, wantsDoP: false, gain: 1,
                      replayGainApplied: false, headroomDB: 0, headroomEstimated: false, headroomEnabled: false,
                      makeSource: { rate, channels, _ in try make(rate, channels) })
    }

    /// Plays 2 seconds followed by `next`; returns how long the first song got to play before the engine moved on.
    private func playThenBroken(_ next: UpcomingTrack) throws -> TimeInterval {
        let processing = ProcessingSettings(eqFilters: [], eqPreampDB: 0, eqName: "", eqBandwidthMapping: .warped,
                                            replayGainMode: .off, replayGainPreampDB: 0, replayGainFallbackDB: 0,
                                            replayGainPreventClipping: false)
        let engine = PlaybackEngine(processing: processing)
        defer { engine.stop() }
        let moved = expectation(description: "engine moved on")
        moved.assertForOverFulfill = false
        var error: Error?
        var drainedToken: UUID?
        var startedAt = Date()
        var elapsed: TimeInterval = 0
        engine.onError = { error = $0; elapsed = Date().timeIntervalSince(startedAt); moved.fulfill() }
        engine.onDrained = { reason in
            if case .reconfigure(let up) = reason { drainedToken = up.token }
            elapsed = Date().timeIntervalSince(startedAt)
            moved.fulfill()
        }
        engine.start(track { FakeSource(rate: $0 > 0 ? $0 : 48_000, channels: $1 > 0 ? $1 : 2, seconds: 2) },
                     at: 0, upcoming: next, paused: false, matchSampleRate: false,
                     onReady: { DispatchQueue.main.async { startedAt = Date() } })
        wait(for: [moved], timeout: 15)
        if let error, !(error is Broken) { throw XCTSkip("No audio output here: \(error)") }
        XCTAssertNil(error, "reported while the first song was still playing")
        XCTAssertEqual(drainedToken, next.token)
        return elapsed
    }

    func testNextSongThatCannotOpenWaitsForTheCurrentOne() throws {
        XCTAssertGreaterThan(try playThenBroken(track { _, _ in throw Broken() }), 1.5)
    }

    func testNextSongThatCannotBeDecodedWaitsForTheCurrentOne() throws {
        let broken = track { FakeSource(rate: $0, channels: $1, seconds: 5, failsOnRead: true) }
        XCTAssertGreaterThan(try playThenBroken(broken), 1.5)
    }
}

/// Build 17: fixes from the third audit.
final class Build17Tests: XCTestCase {
    private func track(_ path: String, modified: Date = Date()) -> Track {
        Track(relativePath: path, fileSize: 1, modified: modified, duration: 200,
              sampleRate: 44_100, channels: 2, formatName: "FLAC")
    }

    func testGraphicEQPreampCoversOverlappingBandsAtEveryRate() throws {
        for preset in EQPreset.all {
            let filters = EQFilter.graphic(gains: preset.gains)
            let preamp = EQMath.safePreampDB(filters)
            for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
                XCTAssertLessThanOrEqual(EQMath.maxBoostDB(filters, sampleRate: rate) + preamp, 0.01,
                                         "\(preset.name) at \(rate)")
            }
            // Flat or only cuts: exactly 0, so a flat EQ is still bypassed.
            if (preset.gains.max() ?? 0) <= 0 { XCTAssertEqual(preamp, 0, preset.name) }
        }
        let bass = try XCTUnwrap(EQPreset.all.first { $0.name == "Bass Boost" })
        XCTAssertEqual(EQMath.safePreampDB(EQFilter.graphic(gains: bass.gains)), -7.13, accuracy: 0.05)
    }

    func testGraphicEQInUseGetsTheSafePreamp() {
        let settings = AppSettings.shared
        // Pure Sound pauses the EQ (preamp 0), and the app keeps it between runs: this test sets it itself.
        let saved = (settings.eqEnabled, settings.eqMode, settings.eqBands, settings.pureSound)
        defer { (settings.eqEnabled, settings.eqMode, settings.eqBands, settings.pureSound) = saved }
        settings.pureSound = false
        settings.eqEnabled = true
        settings.eqMode = .graphic
        settings.eqBands = [0, 0, 0, 6, 6, 0, 0, 0, 0, 0]
        XCTAssertEqual(settings.activeEQ(forOutputUID: "xctest-none").preampDB, -7.18, accuracy: 0.05)
    }

    func testDSDLoudnessFollowsTheGainSetting() throws {
        let settings = AppSettings.shared
        let saved = (settings.dsdGainDB, settings.dsdAutoGain)
        defer { (settings.dsdGainDB, settings.dsdAutoGain) = saved }
        settings.dsdAutoGain = false
        let now = Date()
        let store = LoudnessStore()
        let name = "xctest-\(UUID().uuidString)"
        let dsd = track("\(name).dsf", modified: now), old = track("\(name)-old.dsf", modified: now)
        let flac = track("\(name).flac", modified: now)
        let savedEntries = store.entries
        defer { store.clear(); store.store(savedEntries) }
        store.store([
            dsd.relativePath: LoudnessEntry(modified: now, lufs: -14, peak: 1, albumLUFS: -15, albumPeak: 1, dsdGainDB: 6),
            old.relativePath: LoudnessEntry(modified: now, lufs: -14, peak: 1),
            flac.relativePath: LoudnessEntry(modified: now, lufs: -14, peak: 1),
        ])
        settings.dsdGainDB = 6
        XCTAssertEqual(try XCTUnwrap(store.entry(for: dsd)).lufs, -14, accuracy: 0.001)
        settings.dsdGainDB = 0
        let e = try XCTUnwrap(store.entry(for: dsd))
        XCTAssertEqual(e.lufs, -20, accuracy: 0.001)
        XCTAssertEqual(e.peak, 0.5012, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(e.albumLUFS), -21, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(e.albumPeak), 0.5012, accuracy: 0.001)
        XCTAssertNil(store.entry(for: old), "measured with an unknown gain: measure again")
        XCTAssertEqual(try XCTUnwrap(store.entry(for: flac)).lufs, -14, accuracy: 0.001)
    }

    func testLoudnessSavedByOlderBuildsStillLoads() throws {
        let entry = LoudnessEntry(modified: Date(), lufs: -14, peak: 1, dsdGainDB: 6)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as! [String: Any]
        json.removeValue(forKey: "dsdGainDB")
        let decoded = try JSONDecoder().decode(LoudnessEntry.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.dsdGainDB)
        XCTAssertEqual(decoded.lufs, -14)
    }

    func testClearingCachedLyricsKeepsHandMadeChoices() async throws {
        URLProtocol.registerClass(MockLRCLIBProtocol.self)
        let picked = track("xctest-\(UUID().uuidString)-picked.flac")
        let removed = track("xctest-\(UUID().uuidString)-removed.flac")
        var auto = track("xctest-\(UUID().uuidString)-auto.flac")
        auto.title = "Song"
        auto.artist = "Someone"
        defer {
            MockLRCLIBProtocol.handler = nil
            URLProtocol.unregisterClass(MockLRCLIBProtocol.self)
            [picked, removed, auto].forEach { OnlineLyrics.forget($0) }
        }
        let body = """
        {"id":1,"trackName":"Song","artistName":"Someone","duration":200,"instrumental":false,"plainLyrics":"Hi","syncedLyrics":"[00:01.00]Hi"}
        """
        MockLRCLIBProtocol.handler = { _ in (200, Data(body.utf8)) }
        let fetched = await OnlineLyrics.fetch(for: auto, syncedOnly: true)
        XCTAssertEqual(fetched, "[00:01.00]Hi")
        OnlineLyrics.save(try JSONDecoder().decode(OnlineLyrics.Match.self, from: Data(body.utf8)), for: picked)
        OnlineLyrics.remove(for: removed)

        OnlineLyrics.clearCache()
        XCTAssertNil(OnlineLyrics.cached(for: auto, syncedOnly: true), "automatic lyrics are cleared")
        XCTAssertTrue(OnlineLyrics.isPicked(picked))
        XCTAssertEqual(OnlineLyrics.cached(for: picked, syncedOnly: true), "[00:01.00]Hi")
        XCTAssertEqual(OnlineLyrics.cached(for: removed, syncedOnly: true), "", "still opted out")
    }

    func testPlainLyricsSurviveALaterNetworkError() async {
        URLProtocol.registerClass(MockLRCLIBProtocol.self)
        var song = track("xctest-\(UUID().uuidString).flac")
        song.title = "Song"
        song.artist = "Someone"
        song.album = "Album"
        defer {
            MockLRCLIBProtocol.handler = nil
            URLProtocol.unregisterClass(MockLRCLIBProtocol.self)
            OnlineLyrics.forget(song)
        }
        MockLRCLIBProtocol.handler = { url in
            guard url.path.hasSuffix("/get") else { return (502, Data()) }
            return (200, Data("""
            {"id":1,"trackName":"Song","artistName":"Someone","duration":200,"instrumental":false,"plainLyrics":"Plain","syncedLyrics":null}
            """.utf8))
        }
        let syncedOnly = await OnlineLyrics.fetch(for: song, syncedOnly: true)
        XCTAssertNil(syncedOnly, "still a network error when only synced lyrics are wanted")
        let any = await OnlineLyrics.fetch(for: song, syncedOnly: false)
        XCTAssertEqual(any, "Plain")
        XCTAssertNil(OnlineLyrics.cached(for: song, syncedOnly: false), "looked up again next time")
        XCTAssertEqual(OnlineLyrics.stalePlain(for: song), "Plain", "kept for offline")
    }

    func testExportedPlaylistHasNoInternalFolderIDs() throws {
        let id = UUID().uuidString
        XCTAssertEqual(M3U.portablePath("ext:\(id)/Artist/Album/01 Song.flac"), "Artist/Album/01 Song.flac")
        XCTAssertEqual(M3U.portablePath("Artist/01.flac"), "Artist/01.flac")
        XCTAssertEqual(M3U.portablePath("ext:mine/01.flac"), "ext:mine/01.flac", "a real folder name")
        let playlist = Playlist(id: UUID(), name: "xctest-\(id)", created: Date(),
                                entries: ["ext:\(id)/Artist/01.flac", "Local/02.flac"])
        let url = try M3U.exportFile(playlist, library: LibraryStore())
        defer { try? FileManager.default.removeItem(at: url) }
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("ext:"))
        XCTAssertTrue(text.contains("\nArtist/01.flac\nLocal/02.flac\n"))
    }

    func testRelinkedFolderGetsItsOldIDBack() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("relink-\(UUID().uuidString)", isDirectory: true)
        let other = temp.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let savedIDs = UserDefaults.standard.dictionary(forKey: "unlinkedFolderIDs")
        defer { UserDefaults.standard.set(savedIDs, forKey: "unlinkedFolderIDs") }

        let store = ExternalFolderStore.shared
        XCTAssertTrue(store.addFolder(temp))
        let first = try XCTUnwrap(store.folders.last)
        store.removeFolder(id: first.id)
        XCTAssertTrue(store.addFolder(temp))
        let second = try XCTUnwrap(store.folders.last)
        defer { store.removeFolder(id: second.id) }
        XCTAssertEqual(second.id, first.id)
        XCTAssertTrue(store.addFolder(other))
        let third = try XCTUnwrap(store.folders.last)
        defer { store.removeFolder(id: third.id) }
        XCTAssertNotEqual(third.id, first.id)
    }
}

/// Build 18: small Mac and iPad fixes, and the automatic DSD level.
final class Build18Tests: XCTestCase {
    private func dsdTrack(_ path: String, modified: Date) -> Track {
        Track(relativePath: path, fileSize: 1, modified: modified, duration: 200,
              sampleRate: 2_822_400, channels: 2, formatName: "DSF")
    }

    func testChoosingAPresetTurnsTheEqualizerOn() {
        let settings = AppSettings.shared
        // Pure Sound would show the EQ as "Paused": this test sets it itself.
        let saved = (settings.eqEnabled, settings.eqMode, settings.eqBands, settings.eqPresetName, settings.pureSound)
        defer { (settings.eqEnabled, settings.eqMode, settings.eqBands, settings.eqPresetName, settings.pureSound) = saved }
        settings.pureSound = false
        settings.eqMode = .graphic
        settings.eqEnabled = false
        settings.selectEQPreset(named: "Flat")
        XCTAssertFalse(settings.eqEnabled, "Flat changes nothing, so it doesn't switch the EQ on")
        settings.selectEQPreset(named: "Bass Boost")
        XCTAssertTrue(settings.eqEnabled)
        XCTAssertEqual(settings.eqBands.first, 6)
        XCTAssertEqual(settings.activeEQ(forOutputUID: "xctest-none").name, "Bass Boost")
    }

    func testAutoDSDGainLeavesRoomForThePeak() {
        for peakDB in [-20.0, -7.0, -6.9, -2.18, -1.0, 0.5] {
            let gain = LoudnessEntry.autoDSDGainDB(peakAtZeroGain: pow(10, peakDB / 20))
            XCTAssertLessThanOrEqual(gain, 6)
            XCTAssertLessThanOrEqual(peakDB + gain, -1 + 0.001, "peak \(peakDB)")
            if peakDB > -7 { XCTAssertGreaterThan(peakDB + gain, -1.11, "as loud as it can be, peak \(peakDB)") }
        }
        XCTAssertEqual(LoudnessEntry.autoDSDGainDB(peakAtZeroGain: pow(10, -2.18 / 20)), 1.1, accuracy: 0.001)
    }

    func testAutoDSDGainIsTheSameForAWholeAlbum() throws {
        let now = Date()
        let store = LoudnessStore()
        let savedEntries = store.entries
        defer { store.clear(); store.store(savedEntries) }
        let id = "xctest-\(UUID().uuidString)"
        let quiet = dsdTrack("\(id)/01.dsf", modified: now), loud = dsdTrack("\(id)/02.dsf", modified: now)
        let album = [quiet, loud]
        // Both measured at +6 dB: peaks of -6 and -2 dB at 0 dB gain.
        store.store([quiet.relativePath: LoudnessEntry(modified: now, lufs: -20, peak: 1, dsdGainDB: 6)])
        XCTAssertNil(store.autoDSDGainDB(for: quiet, album: album), "waits for every song")
        XCTAssertNotNil(store.autoDSDGainDB(for: quiet, album: album, skipping: { $0.relativePath == loud.relativePath }))
        store.store([loud.relativePath: LoudnessEntry(modified: now, lufs: -14, peak: pow(10, 4.0 / 20), dsdGainDB: 6)])
        XCTAssertEqual(try XCTUnwrap(store.autoDSDGainDB(for: quiet, album: album)), 1.0, accuracy: 0.11)
        XCTAssertEqual(store.autoDSDGainDB(for: quiet, album: album), store.autoDSDGainDB(for: loud, album: album))
        // A full scan's album peak is used even when only one song is in the queue.
        store.store([quiet.relativePath: LoudnessEntry(modified: now, lufs: -20, peak: 1, albumLUFS: -15,
                                                       albumPeak: pow(10, 5.0 / 20), dsdGainDB: 6)])
        XCTAssertEqual(try XCTUnwrap(store.autoDSDGainDB(for: quiet, album: [quiet])), 0, accuracy: 0.11)
    }

    func testDSDRateOnMacSpeakersAndOnCappedOutputs() {
        let settings = AppSettings.shared
        let saved = settings.dsdPCMRate
        defer { settings.dsdPCMRate = saved }
        settings.dsdPCMRate = 176_400
        XCTAssertEqual(PlayerController.dsdTargetRate(settings: settings, kind: .speaker), 44_100)
        XCTAssertEqual(PlayerController.dsdTargetRate(settings: settings, kind: .speaker, canUseHighRates: true), 88_200)
        XCTAssertEqual(PlayerController.dsdTargetRate(settings: settings, kind: .usbDAC, canUseHighRates: true), 176_400)
        XCTAssertEqual(PlayerController.dsdTargetRate(settings: settings, kind: .bluetoothTransmitter), 88_200)
    }

    func testOfferFromAnOlderAppStillDecodes() throws {
        let offer = CompanionDirectTrackOffer(
            streamID: UUID(), trackHash: "a", cacheKey: "b", fileExtension: "dsf", fileSize: 1, title: "t", artist: "a",
            album: "b", formatName: "DSF", formatDetail: "", qualityLabel: "DSD64", duration: 1, sampleRate: 2_822_400,
            bitDepth: nil, channels: 2, cueStart: nil, cueEnd: nil, startPosition: 0, paused: false, dsdGainDB: 1.1)
        let data = try JSONEncoder().encode(offer)
        XCTAssertEqual(try JSONDecoder().decode(CompanionDirectTrackOffer.self, from: data).dsdGainDB, 1.1)
        var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        json.removeValue(forKey: "dsdGainDB")
        let old = try JSONDecoder().decode(CompanionDirectTrackOffer.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.dsdGainDB)
    }

    func testPlaceholderInitialsAndArtistAlbumLine() {
        XCTAssertEqual(PlaceholderCover.initials(of: "Hotel California"), "HC")
        XCTAssertEqual(PlaceholderCover.initials(of: "  (live) 1977"), "L1")
        XCTAssertEqual(PlaceholderCover.initials(of: "..."), "♪")
        XCTAssertFalse(PlaceholderCover.initials(of: "မြန်မာ သီချင်း").isEmpty)
        XCTAssertEqual(PlaceholderCover.colorIndex(for: "Eagles"), PlaceholderCover.colorIndex(for: "eagles"))
        XCTAssertEqual(artistAlbumLine("Eagles", "Hotel California"), "Eagles · Hotel California")
        XCTAssertEqual(artistAlbumLine("Eagles", "eagles "), "Eagles")
        XCTAssertEqual(artistAlbumLine("", "Album"), "Album")
    }
}

final class Build19Tests: XCTestCase {
    func testEverySidebarScreenIsListedOnce() {
        let listed = AppSection.alwaysVisible + AppSection.library + AppSection.yourMusic
        XCTAssertEqual(listed.count, AppSection.allCases.count)
        XCTAssertEqual(Set(listed), Set(AppSection.allCases))
        XCTAssertEqual(Set(AppSection.allCases.map(\.title)).count, AppSection.allCases.count)
    }

    func testMainButtonOfTheSyncSheet() {
        typealias Sheet = HiResSyncSheet
        XCTAssertEqual(Sheet.mainAction(connected: [], active: [], isDirect: false), .none)
        XCTAssertEqual(Sheet.mainAction(connected: ["mac"], active: [], isDirect: false), .none)
        XCTAssertEqual(Sheet.mainAction(connected: ["mac", "ipad"], active: [], isDirect: false), .playTogether)
        XCTAssertEqual(Sheet.mainAction(connected: ["mac", "ipad"], active: ["mac"], isDirect: true), .playTogether)
        XCTAssertEqual(Sheet.mainAction(connected: ["mac", "ipad"], active: ["mac", "ipad"], isDirect: true), .resync)
        XCTAssertEqual(Sheet.mainAction(connected: ["mac", "ipad"], active: ["mac", "ipad"], isDirect: false), .playTogether)
    }

    func testLyricsAndEqualizerShareTheWindowOnlyWhenItIsWide() {
        XCTAssertEqual(NowPlayingView.sidePanel(text: false, equalizer: false, width: 1400), .none)
        XCTAssertEqual(NowPlayingView.sidePanel(text: true, equalizer: false, width: 800), .text)
        XCTAssertEqual(NowPlayingView.sidePanel(text: true, equalizer: true, width: 1024), .equalizer)
        XCTAssertEqual(NowPlayingView.sidePanel(text: true, equalizer: true, width: 1280), .textAndEqualizer)
        XCTAssertEqual(NowPlayingView.sidePanel(text: false, equalizer: true, width: 1280), .equalizer)
    }

    func testLyricsPickedForAMirroredSongAreKept() {
        let song = OnlineLyrics.mirroredSong(title: "Build19 Song", artist: "Build19 Artist", album: "A", duration: 200)
        defer { OnlineLyrics.forget(song) }
        XCTAssertEqual(OnlineLyrics.suggestedQuery(for: song), "Build19 Artist Build19 Song")
        XCTAssertNil(LyricsLoader.loadPicked(for: song))
        OnlineLyrics.save(OnlineLyrics.Match(id: 1, trackName: "Build19 Song", duration: 200, syncedLyrics: "[00:01.00]One\n[00:02.00]Two"), for: song)
        let again = OnlineLyrics.mirroredSong(title: "Build19 Song", artist: "Build19 Artist", album: "B", duration: 201)
        XCTAssertEqual(LyricsLoader.loadPicked(for: again)?.lines.map(\.text), ["One", "Two"])
        OnlineLyrics.forget(song)
        XCTAssertNil(LyricsLoader.loadPicked(for: again))
    }

    // MARK: Covers

    private func coverTrack(_ path: String, album: String?, artist: String = "Carpenters", artwork: String? = nil) -> Track {
        var t = Track(relativePath: path, fileSize: 1, modified: Date(timeIntervalSince1970: 0), duration: 200,
                      sampleRate: 44_100, channels: 2, formatName: "FLAC")
        t.title = "Yesterday Once More"
        t.artist = artist
        t.album = album
        t.artworkKey = artwork
        return t
    }

    private func tempCoverStore() -> (CoverStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("covers-\(UUID().uuidString)", isDirectory: true)
        return (CoverStore(directory: dir), dir)
    }

    /// A real picture of this size, as PNG.
    private func picture(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    func testCoverOwnerIsTheAlbumOrTheSong() {
        let withAlbum = coverTrack("Carpenters/01.flac", album: "Singles 1969-1981")
        XCTAssertEqual(CoverStore.ownerKey(for: withAlbum), "album:carpenters\u{1F}singles 1969-1981")
        var otherSong = coverTrack("Carpenters/02.flac", album: "SINGLES 1969-1981")
        otherSong.title = "Top of the World"
        XCTAssertEqual(CoverStore.ownerKey(for: otherSong), CoverStore.ownerKey(for: withAlbum))
        XCTAssertEqual(CoverStore.ownerKey(for: coverTrack("Loose/song.flac", album: "  ")), "song:Loose/song.flac")
        XCTAssertEqual(CoverStore.ownerKey(for: coverTrack("Loose/song.flac", album: nil)), "song:Loose/song.flac")
        XCTAssertFalse(CoverStore.canHaveCover(OnlineLyrics.mirroredSong(title: "a", artist: "b", album: "c", duration: 1)))
        XCTAssertFalse(CoverStore.canHaveCover(coverTrack(Track.directStreamPrefix + "abc.flac", album: "x")))
        XCTAssertTrue(CoverStore.canHaveCover(withAlbum))
    }

    func testCoverIsSavedReloadedAndRemoved() throws {
        let (store, dir) = tempCoverStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let track = coverTrack("A/1.flac", album: "Album")
        XCTAssertNil(store.artworkKey(for: track))
        let jpeg = try XCTUnwrap(CoverStore.normalizedJPEG(from: picture(width: 300, height: 300)))
        let key = try XCTUnwrap(store.store(jpeg: jpeg, for: track))
        XCTAssertTrue(key.hasPrefix("own:"))
        XCTAssertEqual(store.artworkKey(for: track), key)
        let file = store.fileURL(hash: String(key.dropFirst(4)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL, dir.standardizedFileURL)

        let reloaded = CoverStore(directory: dir)
        XCTAssertEqual(reloaded.artworkKey(for: coverTrack("A/2.flac", album: "Album")), key)
        reloaded.remove(for: track)
        XCTAssertNil(reloaded.artworkKey(for: track))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(CoverStore(directory: dir).artworkKey(for: track))
    }

    func testMissingCoverFileCountsAsNoCover() throws {
        let (store, dir) = tempCoverStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let track = coverTrack("A/1.flac", album: "Album")
        let jpeg = try XCTUnwrap(CoverStore.normalizedJPEG(from: picture(width: 64, height: 64)))
        let key = try XCTUnwrap(store.store(jpeg: jpeg, for: track))
        try FileManager.default.removeItem(at: store.fileURL(hash: String(key.dropFirst(4))))
        XCTAssertNil(store.artworkKey(for: track))
        XCTAssertTrue(store.allArtworkKeys().isEmpty)
    }

    func testSharedCoverPictureIsKeptWhileInUse() throws {
        let (store, dir) = tempCoverStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = coverTrack("A/1.flac", album: "One")
        let b = coverTrack("B/1.flac", album: "Two")
        let jpeg = try XCTUnwrap(CoverStore.normalizedJPEG(from: picture(width: 100, height: 100)))
        let keyA = try XCTUnwrap(store.store(jpeg: jpeg, for: a))
        let keyB = try XCTUnwrap(store.store(jpeg: jpeg, for: b))
        XCTAssertEqual(keyA, keyB)
        let file = store.fileURL(hash: String(keyA.dropFirst(4)))
        store.remove(for: a)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "album Two still uses it")
        XCTAssertEqual(store.artworkKey(for: b), keyB)
        // Replacing B's cover frees the old picture.
        let other = try XCTUnwrap(CoverStore.normalizedJPEG(from: picture(width: 120, height: 100)))
        XCTAssertNotEqual(store.store(jpeg: other, for: b), keyB)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testCoverRejectsWhatIsNotAPicture() {
        XCTAssertNil(CoverStore.normalizedJPEG(from: Data()))
        XCTAssertNil(CoverStore.normalizedJPEG(from: Data("<html>Not found</html>".utf8)))
        XCTAssertNil(CoverStore.normalizedJPEG(from: Data(repeating: 0xFF, count: 4096)))
        XCTAssertNil(CoverStore.normalizedJPEG(from: Data(count: CoverStore.maxBytes + 1)))
    }

    func testBigCoverIsDownsizedAndLosesItsLocation() throws {
        // A 3000 x 2000 JPEG carrying a GPS location.
        let png = picture(width: 3000, height: 2000)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let tagged = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(tagged, "public.jpeg" as CFString, 1, nil))
        let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 35.68, kCGImagePropertyGPSLatitudeRef: "N",
                                    kCGImagePropertyGPSLongitude: 139.69, kCGImagePropertyGPSLongitudeRef: "E"]
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyGPSDictionary: gps] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let before = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithData(tagged, nil)!, 0, nil) as? [CFString: Any]
        XCTAssertNotNil(before?[kCGImagePropertyGPSDictionary], "the test picture must carry a location")

        let out = try XCTUnwrap(CoverStore.normalizedJPEG(from: tagged as Data))
        let outSource = try XCTUnwrap(CGImageSourceCreateWithData(out as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(outSource) as String?, "public.jpeg")
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(outSource, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 1200)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 800)
        XCTAssertNil(props[kCGImagePropertyGPSDictionary])
        // A small picture is not made bigger.
        let small = try XCTUnwrap(CoverStore.normalizedJPEG(from: picture(width: 200, height: 150)))
        let smallProps = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithData(small as CFData, nil)!, 0, nil) as? [CFString: Any]
        XCTAssertEqual(smallProps?[kCGImagePropertyPixelWidth] as? Int, 200)
    }

    /// Trimmed from real MusicBrainz answers for "Carpenters Yesterday Once More" (2026-12-22).
    private let releaseGroupJSON = """
    {"created":"2026-12-22T12:06:14.381Z","count":46396,"offset":0,"release-groups":[
     {"id":"c7db7c0c-c36c-4771-89b2-e866a1220d68","score":100,"title":"Yesterday Once More","first-release-date":"1973","primary-type":"Single","artist-credit":[{"name":"Carpenters","artist":{"id":"4580d83b-093e-4241-91fb-2dd71f5f1f3f","name":"Carpenters"}}]},
     {"id":"5c192706-5151-3846-9e3e-ee32500dfecd","score":100,"title":"Yesterday Once More","first-release-date":"1984","primary-type":"Album","artist-credit":[{"name":"Carpenters","artist":{"id":"4580d83b-093e-4241-91fb-2dd71f5f1f3f","name":"Carpenters"}}]},
     {"id":"66c65fd4-e482-412f-9c96-d6e31ddcb79f","score":73,"title":"Yesterday Once More","first-release-date":"1991","primary-type":"Single","artist-credit":[{"name":"Quantize","joinphrase":" feat. ","artist":{"id":"x","name":"Quantize"}},{"name":"Adrienne","artist":{"id":"y","name":"Adrienne"}}]}]}
    """

    private let recordingJSON = """
    {"created":"2026-12-22T12:08:02.833Z","count":560516,"offset":0,"recordings":[{"id":"1598333e-5cf8-499d-9fec-c2fb79a0dd11","score":100,"title":"Yesterday Once More","artist-credit":[{"name":"Carpenters"}],"releases":[
     {"id":"f512e0ca-5c44-4e0a-979a-797c083d8ae5","title":"Their Greatest Hits and Finest Performances","date":"1997","artist-credit":[{"name":"Carpenters"}],"release-group":{"id":"74ddb301-67c5-49f9-a586-e8ed36b670de","title":"Their Greatest Hits and Finest Performances","primary-type":"Album"}},
     {"id":"ec67858c-73c3-4463-b81a-9cb8d49ea8fb","title":"Yesterday Once More","date":"1984","artist-credit":[{"name":"Carpenters"}],"release-group":{"id":"5c192706-5151-3846-9e3e-ee32500dfecd","title":"Yesterday Once More","primary-type":"Album","secondary-types":["Compilation"]}},
     {"id":"cb5e17bc-143c-4f9e-ad76-60b6cd378a1e","title":"Yesterday Once More: De Nederlandse singles collectie","date":"2001","artist-credit":[{"name":"Carpenters"}],"release-group":{"id":"cc30b24b-f0da-339a-93b6-de132b6a928b","title":"Carpenters Gold","primary-type":"Album"}},
     {"id":"86e3f6b8-9512-43c2-a3f4-07b974cc8feb","title":"The Complete Singles","artist-credit":[],"release-group":{"id":"f3a24615-4b1d-4302-8099-a25b7fa55b06","title":"The Complete Singles","primary-type":"Album"}}]}]}
    """

    func testCoverSearchResultsAreParsedAndMergedOnce() {
        let groups = CoverSearch.parseReleaseGroups(Data(releaseGroupJSON.utf8))
        XCTAssertEqual(groups.map(\.id), ["c7db7c0c-c36c-4771-89b2-e866a1220d68", "5c192706-5151-3846-9e3e-ee32500dfecd",
                                          "66c65fd4-e482-412f-9c96-d6e31ddcb79f"])
        XCTAssertEqual(groups[0].year, "1973")
        XCTAssertEqual(groups[0].artist, "Carpenters")
        XCTAssertEqual(groups[2].artist, "Quantize feat. Adrienne")
        let songs = CoverSearch.parseRecordings(Data(recordingJSON.utf8))
        XCTAssertEqual(songs.count, 4)
        XCTAssertEqual(songs[3].artist, "Carpenters", "a release without credits falls back to the song's artist")
        XCTAssertNil(songs[3].year)

        let merged = CoverSearch.merge([groups, songs])
        XCTAssertEqual(merged.count, 6, "the 1984 album is found twice but shown once")
        XCTAssertEqual(Set(merged.map(\.id)).count, merged.count)
        XCTAssertEqual(merged.first?.id, "c7db7c0c-c36c-4771-89b2-e866a1220d68")
        XCTAssertEqual(merged.last?.title, "The Complete Singles")
        XCTAssertEqual(CoverSearch.merge([groups, songs], limit: 2).count, 2)
        XCTAssertTrue(CoverSearch.parseReleaseGroups(Data("{\"error\": \"busy\"}".utf8)).isEmpty)
        XCTAssertTrue(CoverSearch.parseRecordings(Data("not json".utf8)).isEmpty)
        XCTAssertEqual(merged[0].imageURL(size: 1200).absoluteString,
                       "https://coverartarchive.org/release-group/c7db7c0c-c36c-4771-89b2-e866a1220d68/front-1200")
    }

    func testCoverSearchWordsAreEncoded() throws {
        let url = try XCTUnwrap(CoverSearch.searchURL(kind: "release-group", query: "Simon & Garfunkel \"Live\" 1+1"))
        let s = url.absoluteString
        XCTAssertTrue(s.hasPrefix("https://musicbrainz.org/ws/2/release-group/?query="))
        XCTAssertTrue(s.contains("Simon%20%26%20Garfunkel%20%22Live%22%201%2B1"), s)
        XCTAssertTrue(s.hasSuffix("&dismax=true&fmt=json&limit=25"), s)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first(where: { $0.name == "query" })?.value, "Simon & Garfunkel \"Live\" 1+1")
        for words in ["မြန်မာ သီချင်း", "中島みゆき 時代"] {
            let u = try XCTUnwrap(CoverSearch.searchURL(kind: "recording", query: words))
            XCTAssertTrue(u.absoluteString.hasPrefix("https://musicbrainz.org/ws/2/recording/?query=%"), u.absoluteString)
            XCTAssertEqual(URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, words)
        }
    }

    func testCoverSearchStartsFromTheAlbumOrTheSong() {
        var withAlbum = coverTrack("C/01.flac", album: "Now & Then (Remastered)")
        withAlbum.albumArtist = "Carpenters"
        XCTAssertEqual(CoverSearch.suggestedQuery(for: withAlbum), "Carpenters Now & Then")
        let noAlbum = coverTrack("C/01.flac", album: nil)
        XCTAssertEqual(CoverSearch.suggestedQuery(for: noAlbum), "Carpenters Yesterday Once More")
    }

    func testOwnCoverIsShownButTheFilesKeyIsKept() throws {
        let (store, dir) = tempCoverStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let embedded = coverTrack("A/1.flac", album: "Album", artwork: "emb:abc")
        let bare = coverTrack("A/2.flac", album: "Album")
        let loose = coverTrack("Loose/x.flac", album: nil)
        let library = LibraryStore(tracks: [embedded, bare, loose], covers: store)
        XCTAssertNil(library.track(atRelativePath: "A/2.flac")?.artworkKey)

        let jpeg = try XCTUnwrap(CoverStore.normalizedJPEG(from: picture(width: 50, height: 50)))
        let key = try XCTUnwrap(store.store(jpeg: jpeg, for: bare))
        library.coversChanged()
        XCTAssertEqual(library.track(atRelativePath: "A/1.flac")?.artworkKey, key)
        XCTAssertEqual(library.track(atRelativePath: "A/2.flac")?.artworkKey, key)
        XCTAssertNil(library.track(atRelativePath: "Loose/x.flac")?.artworkKey)
        XCTAssertEqual(library.tracks.first(where: { $0.relativePath == "A/2.flac" })?.artworkKey, key)
        XCTAssertEqual(library.albums.first(where: { $0.title == "Album" })?.artworkKey, key)
        XCTAssertEqual(library.artists.first?.artworkKey, key)
        // What is saved and given to the next scan keeps the file's own artwork.
        XCTAssertEqual(library.allTracks.first(where: { $0.relativePath == "A/1.flac" })?.artworkKey, "emb:abc")
        XCTAssertNil(library.allTracks.first(where: { $0.relativePath == "A/2.flac" })?.artworkKey)

        store.remove(for: bare)
        library.coversChanged()
        XCTAssertEqual(library.track(atRelativePath: "A/1.flac")?.artworkKey, "emb:abc")
        XCTAssertNil(library.track(atRelativePath: "A/2.flac")?.artworkKey)
    }

    func testQueueTakesTheNewCoverAndKeepsItsEntries() {
        let a = coverTrack("A/1.flac", album: "Album")
        let b = coverTrack("B/1.flac", album: "Other", artwork: "emb:b")
        let queue = [QueueEntry(track: a), QueueEntry(track: b), QueueEntry(track: a)]
        let library: [String: Track] = {
            var newA = a
            newA.artworkKey = "own:123"
            return [a.relativePath: newA, b.relativePath: b]
        }()
        let updated = PlayerController.entriesWithLibraryArtwork(queue) { library[$0.relativePath] }
        XCTAssertEqual(updated?.map(\.id), queue.map(\.id))
        XCTAssertEqual(updated?.map(\.track.artworkKey), ["own:123", "emb:b", "own:123"])
        XCTAssertEqual(updated?.map(\.track.relativePath), queue.map(\.track.relativePath))
        // Nothing new: no change. A song the library doesn't know keeps what it had.
        XCTAssertNil(PlayerController.entriesWithLibraryArtwork(updated ?? []) { library[$0.relativePath] })
        XCTAssertNil(PlayerController.entriesWithLibraryArtwork(queue) { _ in nil })
    }

    func testExactTitleCoversComeFirst() {
        // As MusicBrainz answered "Yesterday Once More" alone: other artists' albums of that name come first.
        let groups = CoverSearch.parseReleaseGroups(Data(releaseGroupJSON.utf8))
        let shuffled = [groups[2], groups[0], groups[1]]  // Quantize first
        let other = CoverCandidate(id: "x1", title: "Golden Country Hits", artist: "Someone", year: "1990", score: 95)
        let songs = CoverSearch.parseRecordings(Data(recordingJSON.utf8))
        XCTAssertEqual(songs.first?.songTitle, "Yesterday Once More")
        XCTAssertEqual(songs.first?.score, 100)
        let ranked = CoverSearch.ranked(albums: [other] + shuffled, songs: songs, query: "yesterday, once more")
        // Exact-title albums, the artist whose songs were found most often first; then the albums of exact-title
        // songs; then the rest.
        XCTAssertEqual(ranked.map(\.id).prefix(3), ["c7db7c0c-c36c-4771-89b2-e866a1220d68",
                                                    "5c192706-5151-3846-9e3e-ee32500dfecd",
                                                    "66c65fd4-e482-412f-9c96-d6e31ddcb79f"])
        XCTAssertEqual(ranked[3].id, "74ddb301-67c5-49f9-a586-e8ed36b670de")
        XCTAssertEqual(ranked.last?.id, "x1")
        XCTAssertEqual(Set(ranked.map(\.id)).count, ranked.count)
        // With the artist in the words, nothing matches exactly: MusicBrainz's own order is kept.
        let withArtist = CoverSearch.ranked(albums: groups, songs: songs, query: "Carpenters Yesterday Once More")
        XCTAssertEqual(Array(withArtist.map(\.id).prefix(3)), groups.map(\.id))
    }

    // MARK: Cover search: busy server, kept answers, artist (Build 20)

    // Trimmed real MusicBrainz answers from 2026-12-22 (the album search "ဝေလ" worked 1 time in 8).
    private let weLaAlbumsJSON = #"{"release-groups": [{"id": "309f5a7f-9c43-4929-a1e5-511bffc12f9e", "score": 100, "title": "ဝေးလုခါ၊ဝေးနေချိန်", "first-release-date": "1988", "artist-credit": [{"name": "စိုင်းထီးဆိုင်", "joinphrase": " & "}, {"name": "ဝီလျှံ၊စ်၊"}]}, {"id": "9587f11e-7fd3-4b26-bd5b-670c1460ebb8", "score": 93, "title": "နီးနီးလေးနဲ့ဝေး", "first-release-date": "2020-11-27", "artist-credit": [{"name": "Doublej"}]}, {"id": "c9707cb6-5f05-4180-ad9c-a0c9a80cb0e4", "score": 89, "title": "ဝေးလွင့်လိပ်ပြာအလွမ်း", "first-release-date": "1994", "artist-credit": [{"name": "မေဆွိ"}]}, {"id": "b314ebc5-cea0-42b1-97e8-0f3407644f46", "score": 70, "title": "ဘာလိုလို", "first-release-date": "2005", "artist-credit": [{"name": "Various Artists"}]}, {"id": "4af2a6d9-445c-497d-9c7f-ae3bee5074be", "score": 69, "title": "လူ", "first-release-date": "2013", "artist-credit": [{"name": "ဇော်ဝင်းထွဋ်"}]}, {"id": "fd4c3059-99fe-46d5-a5f3-b3841c14d1f6", "score": 66, "title": "အဓိပတိဖွား", "first-release-date": "2016-06-11", "artist-credit": [{"name": "ဝေလ"}]}, {"id": "e9cd8682-6e89-46cd-b704-b18f3125033b", "score": 63, "title": "ပါဝါ ၅၄", "first-release-date": "1996", "artist-credit": [{"name": "လေးဖြူ"}]}]}"#
    private let weLaArtistJSON = #"{"release-groups": [{"id": "fd4c3059-99fe-46d5-a5f3-b3841c14d1f6", "score": 100, "title": "အဓိပတိဖွား", "first-release-date": "2016-06-11", "artist-credit": [{"name": "ဝေလ"}]}, {"id": "309f5a7f-9c43-4929-a1e5-511bffc12f9e", "score": 44, "title": "ဝေးလုခါ၊ဝေးနေချိန်", "first-release-date": "1988", "artist-credit": [{"name": "စိုင်းထီးဆိုင်", "joinphrase": " & "}, {"name": "ဝီလျှံ၊စ်၊"}]}]}"#
    private let weLaSongsJSON = #"{"recordings": [{"score": 100, "title": "ဝါသနာလူ", "artist-credit": [{"name": "စိုင်းထီးဆိုင်"}], "releases": [{"release-group": {"id": "309f5a7f-9c43-4929-a1e5-511bffc12f9e", "title": "ဝေးလုခါ၊ဝေးနေချိန်"}, "artist-credit": [{"name": "စိုင်းထီးဆိုင်"}, {"name": "ဝီလျှံ၊မ်၊"}]}]}, {"score": 100, "title": "ဝေးလုခါ", "artist-credit": [{"name": "ဝီလျှံ၊မ်၊"}], "releases": [{"release-group": {"id": "309f5a7f-9c43-4929-a1e5-511bffc12f9e", "title": "ဝေးလုခါ၊ဝေးနေချိန်"}, "artist-credit": [{"name": "စိုင်းထီးဆိုင်"}, {"name": "ဝီလျှံ၊မ်၊"}]}]}, {"score": 99, "title": "ဝေးလဲဝေးပါစေ", "artist-credit": [{"name": "စိုးလွင်လွင်"}], "releases": [{"release-group": {"id": "046a9d67-5501-41b1-8f75-203ae85f86f2", "title": "နန်းလေး"}, "artist-credit": [{"name": "စိုးလွင်လွင်"}]}]}, {"score": 99, "title": "ဝေးဝေးကအိမ်လေး", "artist-credit": [{"name": "ဗဒင်"}], "releases": [{"release-group": {"id": "cf2a50b9-2d58-455a-8808-8fe13dde63d4", "title": "ဒီနေ့"}, "artist-credit": [{"name": "ဗဒင်"}]}]}, {"score": 96, "title": "အားလုံး သို့ လုံးဝ", "artist-credit": [{"name": "ဆုန်သင်းပါရ်"}], "releases": [{"release-group": {"id": "f907fd1c-8ea1-40f1-8c5e-99e52ea38689", "title": "ကိုယ့်အကြောင်းနဲ့ကိုယ်"}, "artist-credit": [{"name": "ဆုန်သင်းပါရ်"}]}]}]}"#
    private let weLaNaungTaSongsJSON = #"{"recordings": [{"score": 100, "title": "နောင်တ", "artist-credit": [{"name": "ဝေလ"}], "releases": [{"release-group": {"id": "fd4c3059-99fe-46d5-a5f3-b3841c14d1f6", "title": "အဓိပတိဖွား"}, "artist-credit": []}]}, {"score": 86, "title": "ကျွန်တော်နှင့်အနုပညာ", "artist-credit": [{"name": "ဝေလ"}], "releases": [{"release-group": {"id": "fd4c3059-99fe-46d5-a5f3-b3841c14d1f6", "title": "အဓိပတိဖွား"}, "artist-credit": []}]}, {"score": 80, "title": "မီးတောင်နဲ့ပင်လယ်ရှိတဲ့အခန်း", "artist-credit": [{"name": "ဝေလ"}], "releases": [{"release-group": {"id": "fd4c3059-99fe-46d5-a5f3-b3841c14d1f6", "title": "အဓိပတိဖွား"}, "artist-credit": []}]}, {"score": 78, "title": "နီးနီးဝေးဝေးတွေးတွေးကြင်နာ", "artist-credit": [{"name": "ဟေမာနေဝင်း"}], "releases": [{"release-group": {"id": "98975228-0804-48c5-ae45-4571dc3f5cef", "title": "ချစ်တဲ့သူငယ်လေ"}, "artist-credit": [{"name": "ဟေမာနေဝင်း"}]}]}]}"#

    private final class FetchLog: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [URL] = []
        func add(_ url: URL) { lock.withLock { list.append(url) } }
        var urls: [URL] { lock.withLock { list } }
    }

    private func tempMusicBrainzCache(maxEntries: Int = 300) -> (MusicBrainzCache, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mb-\(UUID().uuidString)", isDirectory: true)
        return (MusicBrainzCache(directory: dir, maxEntries: maxEntries), dir)
    }

    /// Answers from these JSON texts by URL; any other URL is "busy".
    private func fakeMusicBrainz(_ answers: [URL: String], log: FetchLog) -> CoverSearch.Fetch {
        { url in
            log.add(url)
            guard let text = answers[url] else { throw CoverSearch.Failure.busy }
            return Data(text.utf8)
        }
    }

    func testCoverSearchShowsTheHalfThatWorkedAndAsksOnlyForTheMissingHalf() async throws {
        let (cache, dir) = tempMusicBrainzCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let albumsURL = try XCTUnwrap(CoverSearch.searchURL(kind: "release-group", query: "ဝေလ"))
        let songsURL = try XCTUnwrap(CoverSearch.searchURL(kind: "recording", query: "ဝေလ"))
        let singerURL = try XCTUnwrap(CoverSearch.artistSearchURL(CoverSearch.artistCandidates("ဝေလ")))
        let ownURL = try XCTUnwrap(CoverSearch.artistAlbumsURL(id: "667ac85d-c9dd-477a-a34e-ea92b5236914"))
        let singer = [singerURL: weLaArtistSearchJSON, ownURL: weLaOwnAlbumsJSON]

        // The album search is busy: the rest is shown, and the missing part is named.
        let first = FetchLog()
        let partial = try await CoverSearch.search("ဝေလ", others: true, cache: cache,
                                                   fetch: fakeMusicBrainz(singer.merging([songsURL: weLaSongsJSON]) { a, _ in a },
                                                                          log: first))
        XCTAssertEqual(partial.missing, [.albums])
        XCTAssertFalse(partial.candidates.isEmpty)
        XCTAssertNil(cache.data(for: albumsURL), "a failure is never kept")
        XCTAssertNotNil(cache.data(for: songsURL))

        // Try Again: only the missing album search is asked.
        let second = FetchLog()
        let full = try await CoverSearch.search("ဝေလ", others: true, cache: cache, fetch: fakeMusicBrainz(
            [albumsURL: weLaAlbumsJSON, songsURL: weLaSongsJSON], log: second))
        XCTAssertEqual(second.urls, [albumsURL])
        XCTAssertEqual(full.missing, [])
        XCTAssertEqual(full.artist?.name, "ဝေလ")
        XCTAssertEqual(full.candidates.first?.id, "fd4c3059-99fe-46d5-a5f3-b3841c14d1f6", "ဝေလ's album first")

        // Same words again: the same list, nothing asked.
        let third = FetchLog()
        let again = try await CoverSearch.search("ဝေလ", others: true, cache: cache, fetch: fakeMusicBrainz([:], log: third))
        XCTAssertEqual(third.urls, [])
        XCTAssertEqual(again, full)

        // Everything busy and nothing kept: an error, never "No covers found".
        let (empty, emptyDir) = tempMusicBrainzCache()
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        do {
            _ = try await CoverSearch.search("ဝေလ", cache: empty, fetch: fakeMusicBrainz([:], log: FetchLog()))
            XCTFail("should throw when nothing could be read")
        } catch {
            XCTAssertEqual(error as? CoverSearch.Failure, .busy)
        }
    }

    func testMusicBrainzAnswersAreKeptButErrorsAreNot() async throws {
        let (cache, dir) = tempMusicBrainzCache(maxEntries: 2)
        defer { try? FileManager.default.removeItem(at: dir) }
        let busyPage = #"{"error": "The MusicBrainz web server is currently busy. Please try again later."}"#
        XCTAssertFalse(CoverSearch.isAnswer(Data(busyPage.utf8)))
        XCTAssertFalse(CoverSearch.isAnswer(Data("<html>503</html>".utf8)))
        XCTAssertTrue(CoverSearch.isAnswer(Data(weLaAlbumsJSON.utf8)))
        XCTAssertTrue(CoverSearch.isAnswer(Data(weLaSongsJSON.utf8)))

        // A 200 with a "busy" text inside is not kept either.
        let albumsURL = try XCTUnwrap(CoverSearch.searchURL(kind: "release-group", query: "ဝေလ"))
        let songsURL = try XCTUnwrap(CoverSearch.searchURL(kind: "recording", query: "ဝေလ"))
        let result = try await CoverSearch.search("ဝေလ", cache: cache, fetch: fakeMusicBrainz(
            [albumsURL: busyPage, songsURL: weLaSongsJSON], log: FetchLog()))
        XCTAssertEqual(result.missing, [.albums, .artist], "the singer search was busy too")
        XCTAssertFalse(result.noSuchSinger, "not answered, so not said")
        XCTAssertNil(cache.data(for: albumsURL))

        // Kept on disk: a new cache over the same folder finds it. Older than 30 days: gone.
        let data = try XCTUnwrap(cache.data(for: songsURL))
        XCTAssertEqual(MusicBrainzCache(directory: dir).data(for: songsURL), data)
        XCTAssertNil(MusicBrainzCache(directory: dir).data(for: songsURL, now: Date().addingTimeInterval(31 * 24 * 3600)))
        XCTAssertNotNil(cache.data(for: songsURL, now: Date().addingTimeInterval(29 * 24 * 3600)))

        // Small cap: the oldest files go.
        for i in 0..<4 {
            let url = try XCTUnwrap(URL(string: "https://musicbrainz.org/ws/2/recording/?query=\(i)"))
            cache.store(Data(weLaSongsJSON.utf8), for: url, now: Date().addingTimeInterval(Double(i)))
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(files.count, 2)
    }

    func testCoverSearchOrderIsTheSameEveryTime() {
        let a = CoverCandidate(id: "b-id", title: "Two", artist: "X", score: 90)
        let b = CoverCandidate(id: "a-id", title: "Three", artist: "Y", score: 90)
        let top = CoverCandidate(id: "z-id", title: "One", artist: "Z", score: 100)
        let ranked = CoverSearch.ranked(albums: [a, top, b], songs: [], query: "nothing exact")
        // Higher score first; equal scores keep MusicBrainz's place.
        XCTAssertEqual(ranked.map(\.id), ["z-id", "b-id", "a-id"])
        XCTAssertEqual(CoverSearch.ranked(albums: [a, top, b], songs: [], query: "nothing exact"), ranked)
        // Same score: the earlier place wins (the artist list comes before the plain album list).
        let exact1 = CoverCandidate(id: "m2", title: "Same", artist: "P", score: 80)
        let exact2 = CoverCandidate(id: "m1", title: "Same", artist: "Q", score: 80)
        let tied = CoverSearch.ranked(albums: [exact1], songs: [], query: "same", artistAlbums: [exact2])
        XCTAssertEqual(tied.map(\.id), ["m1", "m2"])
    }

    func testArtistAlbumsComeFirstWithRealWeLaAnswers() async throws {
        let albums = CoverSearch.parseReleaseGroups(Data(weLaAlbumsJSON.utf8))
        let songs = CoverSearch.parseRecordings(Data(weLaSongsJSON.utf8))
        let artistAlbums = CoverSearch.parseReleaseGroups(Data(weLaArtistJSON.utf8))
        XCTAssertEqual(albums.firstIndex { $0.artist == "ဝေလ" }, 5, "MusicBrainz's own order puts ဝေလ 6th")
        XCTAssertFalse(songs.contains { $0.artist == "ဝေလ" }, "the song search alone has no ဝေလ")
        XCTAssertEqual(CoverSearch.comparable("ဝေလ နောင်တ"), CoverSearch.comparable("ဝေလ") + " " + CoverSearch.comparable("နောင်တ"))
        XCTAssertNotEqual(CoverSearch.comparable("ဝေလ"), CoverSearch.comparable("ဝေး"))

        let ranked = CoverSearch.ranked(albums: albums, songs: songs, query: "ဝေလ", artist: "ဝေလ",
                                        artistAlbums: artistAlbums)
        XCTAssertEqual(ranked.first?.id, "fd4c3059-99fe-46d5-a5f3-b3841c14d1f6")
        XCTAssertEqual(Set(ranked.map(\.id)).count, ranked.count)

        // A tagged song: "ဝေလ နောင်တ". The singer is asked first; its album comes first even when the album
        // search is busy.
        let (cache, dir) = tempMusicBrainzCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let words = "ဝေလ နောင်တ"
        let log = FetchLog()
        let singerURL = try XCTUnwrap(CoverSearch.artistSearchURL(CoverSearch.artistCandidates(words, tags: ["ဝေလ"])))
        let found = try await CoverSearch.search(words, tags: ["ဝေလ"], cache: cache, fetch: fakeMusicBrainz([
            singerURL: weLaNaungTaArtistSearchJSON,
            try XCTUnwrap(CoverSearch.artistAlbumsURL(id: "667ac85d-c9dd-477a-a34e-ea92b5236914")): weLaOwnAlbumsJSON,
            try XCTUnwrap(CoverSearch.searchURL(kind: "recording", query: words)): weLaNaungTaSongsJSON,
        ], log: log))
        XCTAssertEqual(log.urls.first, singerURL, "the singer is asked first")
        XCTAssertEqual(found.artist?.name, "ဝေလ")
        XCTAssertFalse(found.artist?.partial ?? true, "the tag counts as all of the name")
        XCTAssertEqual(found.missing, [.albums])
        XCTAssertEqual(found.candidates.first?.id, "fd4c3059-99fe-46d5-a5f3-b3841c14d1f6")

        // An artist tag that isn't in the words (the user typed other words) is not used.
        let names = CoverSearch.artistCandidates("Hotel California", tags: ["ဝေလ"]).map(\.words)
        XCTAssertEqual(names, ["Hotel California", "Hotel", "California"])
    }

    func testCarpentersOrderStaysGoodWithTheArtistTag() {
        let groups = CoverSearch.parseReleaseGroups(Data(releaseGroupJSON.utf8))
        let songs = CoverSearch.parseRecordings(Data(recordingJSON.utf8))
        let shuffled = [groups[2], groups[0], groups[1]]
        // "Carpenters Yesterday Once More" for a song tagged Carpenters: their "Yesterday Once More" albums first.
        let ranked = CoverSearch.ranked(albums: shuffled, songs: songs, query: "Carpenters Yesterday Once More",
                                        artist: "Carpenters")
        XCTAssertEqual(Array(ranked.map(\.id).prefix(3)), ["c7db7c0c-c36c-4771-89b2-e866a1220d68",
                                                           "5c192706-5151-3846-9e3e-ee32500dfecd",
                                                           "74ddb301-67c5-49f9-a586-e8ed36b670de"])
        XCTAssertTrue(ranked.firstIndex { $0.id == "66c65fd4-e482-412f-9c96-d6e31ddcb79f" }! > 2,
                      "another artist's album of that name comes after the artist's own")
        XCTAssertTrue(CoverSearch.words("carpenters yesterday once more", contain: "carpenters"))
        XCTAssertFalse(CoverSearch.words("carpenterson", contain: "carpenters"))
    }

    func testArtistSearchEscapesLuceneCharacters() throws {
        XCTAssertEqual(CoverSearch.luceneEscaped(#"AC/DC "Live" (1977)!"#), #"AC\/DC \"Live\" \(1977\)\!"#)
        let url = try XCTUnwrap(CoverSearch.artistSearchURL(CoverSearch.artistCandidates(#"AC/DC "Live""#)))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "query" }?.value, #""AC\/DC \"Live\"" OR "AC\/DC" OR "\"Live\"""#)
        XCTAssertNil(items.first { $0.name == "dismax" }, "a field query, not plain words")
        XCTAssertTrue(url.absoluteString.hasPrefix("https://musicbrainz.org/ws/2/artist/?query="))
        XCTAssertTrue(url.absoluteString.contains("%20OR%20"), url.absoluteString)
        XCTAssertNil(CoverSearch.artistSearchURL(CoverSearch.artistCandidates("   ")))
        XCTAssertNil(CoverSearch.artistAlbumsURL(id: "1559be23&inc=x"), "only an id goes into the address")
    }

    func testBusyMusicBrainzIsAskedAgainWithGrowingPauses() async {
        XCTAssertTrue(CoverSearch.isBusy(status: 503))
        XCTAssertTrue(CoverSearch.isBusy(status: 429))
        XCTAssertFalse(CoverSearch.isBusy(status: 404))
        XCTAssertFalse(CoverSearch.isBusy(status: 400))
        // Build 22: short pauses first (MusicBrainz often says Retry-After: 1 and works a second later).
        XCTAssertEqual(CoverSearch.retryDelay(attempt: 0, retryAfter: nil), 1.1)
        XCTAssertEqual(CoverSearch.retryDelay(attempt: 0, retryAfter: 4), 4, "Retry-After is honoured")
        XCTAssertEqual(CoverSearch.retryDelay(attempt: 0, retryAfter: 600), 600, "a long Retry-After is always respected")
        XCTAssertEqual(CoverSearch.retryDelay(attempt: 0, retryAfter: 0.2), 1.1, "never under the 1.1 s pacing")
        XCTAssertEqual(CoverSearch.retryDelay(attempt: 0, retryAfter: nil, status: 429), 3, "429 waits longer")
        XCTAssertEqual(CoverSearch.retryDelay(attempt: 30, retryAfter: nil), 3)
        let pauses = (0..<(CoverSearch.maxTries - 1)).map { CoverSearch.retryDelay(attempt: $0, retryAfter: 1) }
        XCTAssertEqual(pauses, [1.1, 1.1, 1.5, 2, 2, 3, 3, 3])
        XCTAssertEqual(CoverSearch.maxTries, 9)
        XCTAssertLessThanOrEqual(pauses.reduce(0, +), CoverSearch.maxBusyWait)

        // Two requests at the same moment get different slots.
        let pacer = CoverSearch.Pacer(interval: 1.1)
        let now = Date()
        let first = await pacer.reserve(now: now)
        let second = await pacer.reserve(now: now)
        let third = await pacer.reserve(now: now)
        XCTAssertEqual(first, 0)
        XCTAssertEqual(second, 1.1, accuracy: 0.0001)
        XCTAssertEqual(third, 2.2, accuracy: 0.0001)
        let later = await pacer.reserve(now: now.addingTimeInterval(10))
        XCTAssertEqual(later, 0)
    }

    func testCoverTileHidesOnlyOnARealNotFound() async throws {
        let url = try XCTUnwrap(URL(string: "https://coverartarchive.org/release-group/x/front-250"))
        let log = FetchLog()
        let notThere = try await CoverSearch.loadThumbnail(url, pause: 0) { log.add($0); return nil }
        XCTAssertEqual(notThere, .notThere)
        XCTAssertEqual(log.urls.count, 1, "a 404 is not asked again")

        let flaky = FetchLog()
        let later = try await CoverSearch.loadThumbnail(url, pause: 0) { u in
            flaky.add(u)
            if flaky.urls.count < 3 { throw CoverSearch.Failure.offline }
            return Data([1, 2, 3])
        }
        XCTAssertEqual(later, .picture(Data([1, 2, 3])), "two failures, then it loads")

        let down = FetchLog()
        let failed = try await CoverSearch.loadThumbnail(url, pause: 0) { u in
            down.add(u)
            throw CoverSearch.Failure.busy
        }
        XCTAssertEqual(failed, .failed, "a network error keeps the tile (Tap to load), it doesn't hide it")
        XCTAssertEqual(down.urls.count, 3)
    }

    func testYourCoversAreListedAndTheSharedFileIsKept() throws {
        let (store, dir) = tempCoverStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(store.recentPictures(), [])
        let first = coverTrack("A/1.flac", album: "First")
        let second = coverTrack("B/1.flac", album: "Second")
        let loose = coverTrack("Loose/x.flac", album: nil)
        let jpegA = try XCTUnwrap(CoverStore.normalizedJPEG(from: picture(width: 60, height: 60)))
        let jpegB = try XCTUnwrap(CoverStore.normalizedJPEG(from: picture(width: 80, height: 60)))
        let keyA = try XCTUnwrap(store.store(jpeg: jpegA, for: first))
        let keyB = try XCTUnwrap(store.store(jpeg: jpegB, for: second))
        let hashA = String(keyA.dropFirst(CoverStore.keyPrefix.count))
        let hashB = String(keyB.dropFirst(CoverStore.keyPrefix.count))
        XCTAssertEqual(store.recentPictures(), [hashB, hashA], "newest first")

        // One tap: the loose song uses A's picture, the same file, and A becomes the newest.
        XCTAssertEqual(store.use(hash: hashA, for: loose), keyA)
        XCTAssertEqual(store.artworkKey(for: loose), keyA)
        XCTAssertEqual(store.recentPictures(), [hashA, hashB], "each picture once")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".jpg") }.count, 2)

        // Removing A from its album keeps the file: the loose song still uses it.
        store.remove(for: first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL(hash: hashA).path))
        XCTAssertEqual(CoverStore(directory: dir).artworkKey(for: loose), keyA)
        // The second album takes A too: B is no longer used, so its file goes.
        XCTAssertEqual(store.use(hash: hashA, for: second), keyA)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(hash: hashB).path))
        XCTAssertEqual(store.recentPictures(), [hashA])
        XCTAssertNil(store.use(hash: "missing", for: first), "a picture whose file is gone can't be used")
        XCTAssertEqual(store.recentPictures(limit: 0), [])
    }

    func testRecentCoverSearchWordsAreRemembered() throws {
        let suite = "cover-words-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recent = RecentCoverSearches(defaults: defaults)
        XCTAssertEqual(recent.all, [])
        for words in ["ဝေလ", "Carpenters", "  ", "Eagles", "carpenters", "A", "B", "C"] { recent.add(words) }
        XCTAssertEqual(recent.all, ["C", "B", "A", "carpenters", "Eagles"], "last 5, newest first, each once")
        recent.add("ဝေလ")
        XCTAssertEqual(recent.all.first, "ဝေလ")
        XCTAssertEqual(recent.all.count, 5)
        XCTAssertEqual(RecentCoverSearches(defaults: defaults).all, recent.all, "kept in UserDefaults")
        recent.clear()
        XCTAssertEqual(recent.all, [])
    }

    // MARK: Cover search: singer first (Build 21)

    // Trimmed real MusicBrainz answers from 2026-12-22 and 2026-12-23.
    private let herArtistJSON = ##"{"artists": [{"id": "1559be23-dcbc-447c-95b9-34d7fa65a928", "score": 100, "name": "ဝိုင်းစုခိုင်သိန်း", "sort-name": "Wyne Su Khine Thein", "aliases": [{"name": "Wyne Su Khine Thein", "sort-name": "Wyne Su Khine Thein"}]}]}"##
    private let wrongArtistJSON = ##"{"artists": []}"##
    private let weLaArtistSearchJSON = ##"{"artists": [{"id": "667ac85d-c9dd-477a-a34e-ea92b5236914", "score": 100, "name": "ဝေလ", "sort-name": "Wai La"}, {"id": "b98f45c4-aeab-4729-80b3-ac60e0a03d49", "score": 88, "name": "ဝီလျှံ၊မ်၊", "sort-name": "William", "aliases": [{"name": "William", "sort-name": "William"}]}]}"##
    private let weLaNaungTaArtistSearchJSON = ##"{"artists": [{"id": "667ac85d-c9dd-477a-a34e-ea92b5236914", "score": 100, "name": "ဝေလ", "sort-name": "Wai La"}, {"id": "b98f45c4-aeab-4729-80b3-ac60e0a03d49", "score": 88, "name": "ဝီလျှံ၊မ်၊", "sort-name": "William", "aliases": [{"name": "William", "sort-name": "William"}]}]}"##
    private let yeLayArtistJSON = ##"{"artists": [{"id": "cadcfb9d-f791-45b3-915e-0740374bbc5a", "score": 100, "name": "ရဲလေး", "sort-name": "Ye' Lay", "aliases": [{"name": "Ye' Lay", "sort-name": "Ye' Lay"}]}, {"id": "9f4de5f1-f372-4282-bfa8-14c3ef470468", "score": 79, "name": "စီဖူးရာလ်", "sort-name": "Si Phu Rar", "aliases": [{"name": "Si Phu Rar", "sort-name": "Si, Phu Rar"}]}]}"##
    private let latinArtistJSON = ##"{"artists": [{"id": "1559be23-dcbc-447c-95b9-34d7fa65a928", "score": 100, "name": "ဝိုင်းစုခိုင်သိန်း", "sort-name": "Wyne Su Khine Thein", "aliases": [{"name": "Wyne Su Khine Thein", "sort-name": "Wyne Su Khine Thein"}]}, {"id": "83c2caa1-e92e-49c4-ac30-69a3edaf11c5", "score": 15, "name": "Aharon Wyne", "sort-name": "Wyne, Aharon"}, {"id": "ba85f76f-6850-4cfe-9d3a-c18680815263", "score": 15, "name": "tomy wyne", "sort-name": "tomy wyne", "disambiguation": "Artist"}, {"id": "104c7fce-dbc2-48bf-bbe0-844aa3244832", "score": 14, "name": "Thein Zaw", "sort-name": "Thein Zaw"}]}"##
    private let carpentersArtistSearchJSON = ##"{"artists": [{"id": "289ec1e9-22c7-46d0-9c03-7316b7469f5d", "score": 100, "name": "Carpenters Once More", "sort-name": "Carpenters Once More", "disambiguation": "Carpenters tribute"}, {"id": "9089a5fb-f757-427e-a3ec-badfb998532e", "score": 85, "name": "Once More", "sort-name": "Once More", "disambiguation": "San Antonio screamo"}, {"id": "9884290c-2860-4f82-b57c-2826d27e0ffe", "score": 85, "name": "Once More", "sort-name": "Once More", "disambiguation": "Belgian 1970/80s Pop/New Wave band"}, {"id": "4580d83b-093e-4241-91fb-2dd71f5f1f3f", "score": 78, "name": "Carpenters", "sort-name": "Carpenters", "aliases": [{"name": "カーペンターズ", "sort-name": "カーペンターズ"}, {"name": "The Carpenters", "sort-name": "The Carpenters"}]}, {"id": "8c843813-c92a-4d21-9ca5-2907f8228313", "score": 66, "name": "Once More (Than Never)", "sort-name": "Once More Than Never"}, {"id": "7d07709e-fc49-4089-9360-5aac5af658c3", "score": 65, "name": "久保達也", "sort-name": "Kubo Tatsuya", "disambiguation": "character from Dousoukai ~Yesterday Once More~"}]}"##
    private let yesterdayArtistSearchJSON = ##"{"artists": [{"id": "7d07709e-fc49-4089-9360-5aac5af658c3", "score": 100, "name": "久保達也", "sort-name": "Kubo Tatsuya", "disambiguation": "character from Dousoukai ~Yesterday Once More~"}, {"id": "c4bf9cee-4a68-46d9-9245-21e41acb6da2", "score": 100, "name": "秋山みどり", "sort-name": "Akiyama Midori", "disambiguation": "character from Dousoukai ~Yesterday Once More~"}, {"id": "a38b8f42-d1f0-47f1-a661-6feca9538236", "score": 100, "name": "小早川瑞穂", "sort-name": "Kobayakawa Mizuho", "disambiguation": "character from Dousoukai ~Yesterday Once More~"}, {"id": "061967ec-e5d1-493f-9792-08dbad967b60", "score": 100, "name": "滝口洋介", "sort-name": "Takiguchi Yousuke", "disambiguation": "character from Dousoukai ~Yesterday Once More~"}, {"id": "9089a5fb-f757-427e-a3ec-badfb998532e", "score": 92, "name": "Once More", "sort-name": "Once More", "disambiguation": "San Antonio screamo"}, {"id": "9884290c-2860-4f82-b57c-2826d27e0ffe", "score": 92, "name": "Once More", "sort-name": "Once More", "disambiguation": "Belgian 1970/80s Pop/New Wave band"}, {"id": "289ec1e9-22c7-46d0-9c03-7316b7469f5d", "score": 80, "name": "Carpenters Once More", "sort-name": "Carpenters Once More", "disambiguation": "Carpenters tribute"}, {"id": "8c843813-c92a-4d21-9ca5-2907f8228313", "score": 72, "name": "Once More (Than Never)", "sort-name": "Once More Than Never"}, {"id": "7dd27037-919a-482d-96cc-af47ef78d736", "score": 66, "name": "Once More Into the Bleach", "sort-name": "Once More Into the Bleach"}, {"id": "89ad4ac3-39f7-470e-963a-56509c546377", "score": 60, "name": "Various Artists", "sort-name": "Various Artists", "disambiguation": "add compilations to this artist", "aliases": [{"name": "他", "sort-name": "hoka"}, {"name": "Le Vrai Rap Français", "sort-name": "Le Vrai Rap Français"}, {"name": "versch. Künstler", "sort-name": "versch. Künstler"}, {"name": "Variuos", "sort-name": "Variuos"}]}, {"id": "b15ebd71-a252-417d-9e1c-3e6863da68f8", "score": 59, "name": "Faith No More", "sort-name": "Faith No More", "aliases": [{"name": "페이스 노 모어", "sort-name": "페이스 노 모어"}, {"name": "フェイス・ノー・モア", "sort-name": "フェイス・ノー・モア"}, {"name": "FNM", "sort-name": "FNM"}]}, {"id": "3c266653-0bdb-4699-a6ec-a42f1d5ded54", "score": 58, "name": "MORE MORE JUMP!", "sort-name": "MORE MORE JUMP!", "disambiguation": "プロジェクトセカイ", "aliases": [{"name": "MMJ!", "sort-name": "MMJ!"}, {"name": "MORE MORE JUMP!", "sort-name": "モアモアジャンプ"}, {"name": "MORE MORE JUMP!", "sort-name": "MORE MORE JUMP!"}]}, {"id": "92708b27-0419-4ee7-9ffd-da3997f2a14a", "score": 57, "name": "yesterday", "sort-name": "yesterday", "disambiguation": "Rapper"}, {"id": "3131e083-e100-4748-96fb-8e40294fdaf8", "score": 55, "name": "Yesterday", "sort-name": "Yesterday", "disambiguation": "\"Yo Soy Monarquico\" \"I get shy\""}, {"id": "df1d59eb-d55b-4c76-800c-86a0f8b448c6", "score": 55, "name": "Yesterday", "sort-name": "Yesterday", "disambiguation": "Portuguese singer"}, {"id": "f5de1d78-398f-4f56-b266-bd2a1562c384", "score": 55, "name": "Yesterday", "sort-name": "Yesterday", "disambiguation": "Beatles Tribute"}, {"id": "7dfd4a6f-5a28-4926-a8e3-4f532f813a7b", "score": 55, "name": "Beny Moré", "sort-name": "Moré, Beny", "disambiguation": "Cuban singer and bandleader", "aliases": [{"name": "ベニー・モア", "sort-name": "ベニー・モア"}, {"name": "Beno Moré", "sort-name": "Beno Moré"}, {"name": "Bartolomé Maximiliano Moré Gutiérrez", "sort-name": "Moré Gutiérrez, Bartolomé Maximiliano"}, {"name": "Beny Moré", "sort-name": "Moré, Beny"}]}, {"id": "e773e9a3-cadd-41d2-a7e9-4ca097ae5a3f", "score": 55, "name": "Y&T", "sort-name": "Y&T", "aliases": [{"name": "Y&T", "sort-name": "Y&T"}, {"name": "Yesterday and Today", "sort-name": "Yesterday and Today"}, {"name": "Yesterday & Today", "sort-name": "Yesterday & Today"}, {"name": "Y and T", "sort-name": "Y and T"}]}, {"id": "3dd35366-4551-4818-bc87-c0fd83f002b1", "score": 55, "name": "Melba Moore", "sort-name": "Moore, Melba", "aliases": [{"name": "Melba More", "sort-name": "Melba More"}]}]}"##
    private let herAlbumsJSON = ##"{"release-group-count": 5, "release-groups": [{"id": "0abfd52a-eed8-45af-9209-5cdcbd00e202", "title": "မျက်လှည့်", "primary-type": "Album", "secondary-types": [], "first-release-date": "2011-01-10"}, {"id": "4de235bc-455f-4655-bc6b-e9e297f31b93", "title": "မက်လောက်စရာ", "primary-type": "Album", "secondary-types": [], "first-release-date": "2009"}, {"id": "584a54e9-b2ff-4cff-9b08-4a71f09ece56", "title": "ဂါ", "primary-type": "Album", "secondary-types": [], "first-release-date": "2016-10-22"}, {"id": "c55e7332-27a0-4da2-92f2-ab184bc0945b", "title": "ခါချနေရတယ်", "primary-type": "Album", "secondary-types": [], "first-release-date": "2015-02-10"}, {"id": "f068f35b-e366-45c1-be24-4b6fd7ab0577", "title": "အာဘွား", "primary-type": "Album", "secondary-types": [], "first-release-date": "2013-10-27"}]}"##
    private let weLaOwnAlbumsJSON = ##"{"release-group-count": 1, "release-groups": [{"id": "fd4c3059-99fe-46d5-a5f3-b3841c14d1f6", "title": "အဓိပတိဖွား", "primary-type": "Album", "secondary-types": [], "first-release-date": "2016-06-11"}]}"##
    private let yeLayAlbumsJSON = ##"{"release-group-count": 0, "release-groups": []}"##
    private let carpentersOwnAlbumsJSON = ##"{"release-group-count": 126, "release-groups": [{"id": "0012e22d-2a93-427a-ac9b-d7aa316366b3", "title": "Superstar", "primary-type": "Single", "secondary-types": [], "first-release-date": "1971-08-12"}, {"id": "01954992-ae47-4d12-97d4-054bf6e8a592", "title": "We’ve Only Just Begun", "primary-type": "EP", "secondary-types": [], "first-release-date": "1970"}, {"id": "0a894864-3a05-301f-a7a4-ac4af8a48b0f", "title": "Passage", "primary-type": "Album", "secondary-types": [], "first-release-date": "1977-09-23"}, {"id": "24ff24d1-57e6-40fd-895c-7ab3c9425d60", "title": "The Road to Yesterday", "primary-type": "Album", "secondary-types": ["Live"], "first-release-date": "2020-04-03"}, {"id": "33b1f321-fb87-404f-afd2-998219679d4d", "title": "Voice of the Heart", "primary-type": "Album", "secondary-types": [], "first-release-date": "1983-10-18"}, {"id": "5c192706-5151-3846-9e3e-ee32500dfecd", "title": "Yesterday Once More", "primary-type": "Album", "secondary-types": ["Compilation"], "first-release-date": "1984"}, {"id": "5d10c3a5-71a5-30a4-85a9-ded51054d97c", "title": "Now & Then", "primary-type": "Album", "secondary-types": [], "first-release-date": "1973-05-09"}, {"id": "6e4d82d5-d899-3a9d-8524-921e9a7f611c", "title": "Yesterday Once More", "primary-type": "Album", "secondary-types": ["Compilation"], "first-release-date": ""}, {"id": "74ddb301-67c5-49f9-a586-e8ed36b670de", "title": "Their Greatest Hits and Finest Performances", "primary-type": "Album", "secondary-types": ["Compilation"], "first-release-date": "1997"}]}"##
    private let herDismaxAlbumsJSON = ##"{"release-groups": [{"id": "d0589b7e-544e-42a0-9c71-56024ae2bf5a", "score": 100, "title": "ရတနာနှင့်ခေါင်းစီးသီချင်းများ", "first-release-date": "1996", "artist-credit": [{"name": "စိုင်းထီးဆိုင်"}]}, {"id": "17f5e9df-5162-41f5-9779-b1c6bd8f52f3", "score": 91, "title": "အဲလက်စ်နှင့်သူ၏သီချင်းများ", "first-release-date": "2003", "artist-credit": [{"name": "အဲလက်စ်"}]}, {"id": "2b9461f6-8111-49a1-99af-1c1d8f47b92b", "score": 85, "title": "ဆောင်းနှင်းမြူနဲ့ ကိုယ့်ချစ်သူ", "artist-credit": [{"name": "လွှမ်းမိုး"}]}]}"##
    private let herDismaxSongsJSON = ##"{"recordings": [{"score": 100, "title": "ငါ့ချစ်သူ", "artist-credit": [{"name": "အဲလက်စ်"}], "releases": [{"release-group": {"id": "ec1b9da0-a465-4cf4-8878-44a2bc1cb1c5", "title": "Romansan ရှစ်နှစ်မြောက်နှစ်ပတ်လည်"}, "artist-credit": [{"name": "Various Artists"}]}]}, {"score": 99, "title": "ငြီးငွေ့ခြင်းနေ့စွဲများ", "artist-credit": [{"name": "လေးဖြူ"}], "releases": [{"release-group": {"id": "1f882606-4701-42f0-aa6d-520e14c56025", "title": "လိပ်ပြာ"}, "artist-credit": [{"name": "လေးဖြူ"}]}]}]}"##
    private let emptyAlbumsJSON = #"{"release-groups": []}"#
    private let emptySongsJSON = #"{"recordings": []}"#
    private let herID = "1559be23-dcbc-447c-95b9-34d7fa65a928"

    /// Answers for one search: singer search, the singer's own list, the album and song search.
    private func answers(_ words: String, tags: [String] = [], artist: String? = nil, ownID: String? = nil,
                         own: String? = nil, albums: String? = nil, songs: String? = nil) throws -> [URL: String] {
        var map: [URL: String] = [:]
        let w = CoverSearch.cleanedWords(words)
        if let artist { map[try XCTUnwrap(CoverSearch.artistSearchURL(CoverSearch.artistCandidates(w, tags: tags)))] = artist }
        if let ownID, let own { map[try XCTUnwrap(CoverSearch.artistAlbumsURL(id: ownID))] = own }
        if let albums { map[try XCTUnwrap(CoverSearch.searchURL(kind: "release-group", query: w))] = albums }
        if let songs { map[try XCTUnwrap(CoverSearch.searchURL(kind: "recording", query: w))] = songs }
        return map
    }

    func testNameFoldingKeepsBurmeseSigns() {
        typealias C = CoverSearch
        XCTAssertNotEqual(C.nameKey("ဝိုင်းစုခိုင်သိန်း"), C.nameKey("ဝိုင်းဆုခိုင်သိန်း"))
        XCTAssertNotEqual(C.nameKey("ဝိုင်းစုခိုင်သိန်း"), C.nameKey("ဝင်းစခင်သန်း"), "vowel signs are kept")
        XCTAssertNotEqual(C.nameKey("ရဲလေး"), C.nameKey("ရလေး"))
        XCTAssertNotEqual(C.nameKey("ပြည့်"), C.nameKey("ပြည"), "dot below and asat are kept")
        XCTAssertNotEqual(C.nameKey("ガ"), C.nameKey("カ"))
        XCTAssertNotEqual(C.nameKey("ที่"), C.nameKey("ท"))
        XCTAssertNotEqual(C.nameKey("कि"), C.nameKey("क"))
        XCTAssertEqual(C.nameKey("Beyoncé"), C.nameKey("beyonce"), "Latin accents still fold")
        XCTAssertEqual(C.nameKey("Phyu Phyu Kyaw Thein"), C.nameKey("phyu-phyu  kyaw thein"))
        XCTAssertEqual(C.nameKey("ဖြူဖြူ ကျော်သိန်း"), C.nameKey("ဖြူဖြူကျော်သိန်း"), "spaces don't count")
        XCTAssertEqual(C.cleanedWords("  e\u{301}  "), "\u{e9}", "trimmed and composed")
        if Myanmar.canConvert {
            XCTAssertEqual(C.cleanedWords("\u{1031}\u{1019}\u{102C}\u{1004}\u{1039}"), "\u{1019}\u{1031}\u{102C}\u{1004}\u{103A}",
                           "Zawgyi words are searched as Unicode")
        }
    }

    func testSingerCandidatesAreTheTagsTheWordsAndTheirEnds() {
        let carp = CoverSearch.artistCandidates("Carpenters Yesterday Once More")
        XCTAssertEqual(carp.map(\.words), ["Carpenters Yesterday Once More", "Carpenters Yesterday Once", "Yesterday Once More",
                                           "Carpenters Yesterday", "Once More", "Carpenters", "More"])
        XCTAssertEqual(carp.map(\.partial), [false, true, true, true, true, true, true])
        let tagged = CoverSearch.artistCandidates("ဝေလ နောင်တ", tags: ["ဝေလ feat. Someone", "Unknown"])
        XCTAssertEqual(tagged.map(\.words), ["ဝေလ", "ဝေလ နောင်တ", "နောင်တ"], "the tag first, then the words, each once")
        XCTAssertEqual(tagged.map(\.partial), [false, false, true])
        XCTAssertEqual(CoverSearch.artistCandidates("ဝိုင်းစုခိုင်သိန်း").map(\.words), ["ဝိုင်းစုခိုင်သိန်း"])
        XCTAssertEqual(CoverSearch.artistCandidates("a b c d e f g").count, 9, "all the words plus up to 4 at each end")
        XCTAssertTrue(CoverSearch.artistCandidates("  ").isEmpty)
    }

    func testOnlyASingerNameShowsHerAlbumsAndWaitsForTheRest() async throws {
        let (cache, dir) = tempMusicBrainzCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let words = "ဝိုင်းစုခိုင်သိန်း"
        let map = try answers(words, artist: herArtistJSON, ownID: herID, own: herAlbumsJSON,
                              albums: herDismaxAlbumsJSON, songs: herDismaxSongsJSON)
        let log = FetchLog()
        let found = try await CoverSearch.search(words, cache: cache, fetch: fakeMusicBrainz(map, log: log))
        XCTAssertEqual(log.urls.count, 2, "the singer and her albums only")
        XCTAssertEqual(found.artist?.id, herID)
        XCTAssertEqual(found.artist?.name, words)
        XCTAssertTrue(found.othersWaiting, "Show Other Results")
        XCTAssertEqual(found.artistAlbums.map(\.title), ["ဂါ", "ခါချနေရတယ်", "အာဘွား", "မျက်လှည့်", "မက်လောက်စရာ"],
                       "her 5 albums, newest first")
        XCTAssertTrue(found.artistAlbums.allSatisfy { $0.artist == words })
        XCTAssertTrue(found.others.isEmpty)
        XCTAssertFalse(found.noSuchSinger)

        // Show Other Results: the album and song search, below and without her albums.
        let more = FetchLog()
        let all = try await CoverSearch.search(words, others: true, cache: cache, fetch: fakeMusicBrainz(map, log: more))
        XCTAssertEqual(more.urls.count, 2, "only the two searches not asked yet")
        XCTAssertFalse(all.othersWaiting)
        XCTAssertEqual(all.artistAlbums, found.artistAlbums)
        XCTAssertFalse(all.others.isEmpty)
        XCTAssertTrue(Set(all.others.map(\.id)).isDisjoint(with: all.artistAlbums.map(\.id)))
        XCTAssertEqual(all.candidates.prefix(5).map(\.id), found.artistAlbums.map(\.id), "her albums come first")
    }

    func testLatinSpellingFindsTheSameSinger() async throws {
        let (cache, dir) = tempMusicBrainzCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let words = "Wyne Su Khine Thein"
        let found = try await CoverSearch.search(words, cache: cache, fetch: fakeMusicBrainz(
            try answers(words, artist: latinArtistJSON, ownID: herID, own: herAlbumsJSON), log: FetchLog()))
        XCTAssertEqual(found.artist?.name, "ဝိုင်းစုခိုင်သိန်း", "found by her alias, shown by her name")
        XCTAssertEqual(found.artistAlbums.count, 5)
        XCTAssertTrue(found.othersWaiting)
    }

    func testAWrongSpellingIsNeverAnExactSinger() async throws {
        // Even if MusicBrainz offered her for the wrong spelling, it isn't her name.
        let wrong = "ဝိုင်းဆုခိုင်သိန်း"
        let her = CoverSearch.parseArtists(Data(herArtistJSON.utf8))
        XCTAssertEqual(her.first?.allNames.first, "ဝိုင်းစုခိုင်သိန်း")
        XCTAssertTrue(CoverSearch.matchingArtists(her, candidates: CoverSearch.artistCandidates(wrong)).isEmpty)

        // The real answer for the wrong spelling has no singer: the album and song search, with the line.
        // (Its album and song answers here are the ones for the right spelling, trimmed: similar results.)
        let (cache, dir) = tempMusicBrainzCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let found = try await CoverSearch.search(wrong, cache: cache, fetch: fakeMusicBrainz(
            try answers(wrong, artist: wrongArtistJSON, albums: herDismaxAlbumsJSON, songs: herDismaxSongsJSON),
            log: FetchLog()))
        XCTAssertNil(found.artist)
        XCTAssertTrue(found.noSuchSinger, "No singer with exactly this name.")
        XCTAssertFalse(found.others.isEmpty)
        XCTAssertEqual(found.missing, [])
    }

    func testASingerWithoutAlbumsGetsTheOtherSearchAtOnce() async throws {
        let (cache, dir) = tempMusicBrainzCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let words = "ရဲလေး"
        let log = FetchLog()
        let found = try await CoverSearch.search(words, cache: cache, fetch: fakeMusicBrainz(
            try answers(words, artist: yeLayArtistJSON, ownID: "cadcfb9d-f791-45b3-915e-0740374bbc5a", own: yeLayAlbumsJSON,
                        albums: emptyAlbumsJSON, songs: emptySongsJSON), log: log))
        XCTAssertEqual(found.artist?.name, "ရဲလေး")
        XCTAssertTrue(found.artistAlbums.isEmpty, "MusicBrainz has no albums for him")
        XCTAssertFalse(found.othersWaiting)
        XCTAssertEqual(log.urls.count, 4, "no albums, so the other search runs at once")
        XCTAssertFalse(found.noSuchSinger)
        XCTAssertTrue(found.candidates.isEmpty)
    }

    func testFirstWordsFindTheSingerWhenTheResultsAgree() async throws {
        // "ဝေလ နောင်တ" without tags: ဝေလ matches the first word, and the song search has his "နောင်တ".
        let (cache, dir) = tempMusicBrainzCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let words = "ဝေလ နောင်တ"
        let found = try await CoverSearch.search(words, cache: cache, fetch: fakeMusicBrainz(
            try answers(words, artist: weLaNaungTaArtistSearchJSON, ownID: "667ac85d-c9dd-477a-a34e-ea92b5236914",
                        own: weLaOwnAlbumsJSON, albums: emptyAlbumsJSON, songs: weLaNaungTaSongsJSON), log: FetchLog()))
        XCTAssertEqual(found.artist?.name, "ဝေလ")
        XCTAssertTrue(found.artist?.partial ?? false)
        XCTAssertEqual(found.artistAlbums.first?.id, "fd4c3059-99fe-46d5-a5f3-b3841c14d1f6")
        XCTAssertFalse(found.others.contains { $0.id == "fd4c3059-99fe-46d5-a5f3-b3841c14d1f6" }, "each album once")
    }

    func testCarpentersYesterdayOnceMoreFindsTheirAlbumsFirst() async throws {
        let (cache, dir) = tempMusicBrainzCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let words = "Carpenters Yesterday Once More"
        let carpentersID = "4580d83b-093e-4241-91fb-2dd71f5f1f3f"
        let found = try await CoverSearch.search(words, cache: cache, fetch: fakeMusicBrainz(
            try answers(words, artist: carpentersArtistSearchJSON, ownID: carpentersID, own: carpentersOwnAlbumsJSON,
                        albums: releaseGroupJSON, songs: recordingJSON), log: FetchLog()))
        XCTAssertEqual(found.artist?.id, carpentersID, "not the tribute band \"Carpenters Once More\" or \"Once More\"")
        XCTAssertEqual(found.artist?.words, "Carpenters")
        XCTAssertEqual(Array(found.artistAlbums.map(\.id).prefix(4)), [
            "5c192706-5151-3846-9e3e-ee32500dfecd",  // Yesterday Once More (1984), in their own list
            "6e4d82d5-d899-3a9d-8524-921e9a7f611c",  // Yesterday Once More (no year), in their own list
            "c7db7c0c-c36c-4771-89b2-e866a1220d68",  // the 1973 single, found by the album search
            "74ddb301-67c5-49f9-a586-e8ed36b670de",  // holds their song "Yesterday Once More"
        ])
        XCTAssertEqual(found.others.first?.id, "66c65fd4-e482-412f-9c96-d6e31ddcb79f", "another artist's song of that name")
        // The 40-tile cap is applied after the singer's albums are taken out, so other artists still show.
        let many = (0..<60).map { CoverCandidate(id: "own-\($0)", title: "Album \($0)", artist: "Carpenters", score: 100) }
        let ownList = #"{"release-groups": ["# + many.map { #"{"id": "\#($0.id)", "title": "\#($0.title)"}"# }
            .joined(separator: ", ") + "]}"
        let albumsList = #"{"release-groups": ["# + (many.map { #"{"id": "\#($0.id)", "score": 100, "title": "\#($0.title)", "artist-credit": [{"name": "Carpenters"}]}"# }
            + [#"{"id": "other-1", "score": 50, "title": "Yesterday Once More", "artist-credit": [{"name": "Quantize"}]}"#])
            .joined(separator: ", ") + "]}"
        let (cache2, dir2) = tempMusicBrainzCache()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let crowded = try await CoverSearch.search(words, cache: cache2, fetch: fakeMusicBrainz(
            try answers(words, artist: carpentersArtistSearchJSON, ownID: carpentersID, own: ownList,
                        albums: albumsList, songs: recordingJSON), log: FetchLog()))
        XCTAssertTrue(crowded.others.contains { $0.id == "other-1" }, "other artists still show")
        XCTAssertTrue(Set(found.others.map(\.id)).isDisjoint(with: found.artistAlbums.map(\.id)))
        XCTAssertFalse(found.othersWaiting)
        // The other albums holding that song, then their own list: albums (newest first), then the EP and the single,
        // then compilations and live.
        XCTAssertEqual(found.artistAlbums.dropFirst(4).prefix(2).map(\.title), ["Carpenters Gold", "The Complete Singles"])
        let rest = found.artistAlbums.dropFirst(6).map(\.title)
        XCTAssertEqual(Array(rest.prefix(3)), ["Voice of the Heart", "Passage", "Now & Then"])
        XCTAssertEqual(Array(rest.dropFirst(3).prefix(2)), ["We’ve Only Just Begun", "Superstar"])
    }

    func testYesterdayOnceMoreAloneStaysAsBefore() async throws {
        // Singers named "Once More", "Yesterday" and "More" exist, but none has these words with the rest.
        let (cache, dir) = tempMusicBrainzCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let words = "Yesterday Once More"
        let groups = CoverSearch.parseReleaseGroups(Data(releaseGroupJSON.utf8))
        let songs = CoverSearch.parseRecordings(Data(recordingJSON.utf8))
        let found = try await CoverSearch.search(words, cache: cache, fetch: fakeMusicBrainz(
            try answers(words, artist: yesterdayArtistSearchJSON, albums: releaseGroupJSON, songs: recordingJSON),
            log: FetchLog()))
        XCTAssertNil(found.artist, "no \"Albums by Once More\"")
        XCTAssertFalse(found.noSuchSinger, "exact titles were found, so no warning line")
        XCTAssertEqual(found.others, CoverSearch.ranked(albums: groups, songs: songs, query: words), "Build 20's order")
        XCTAssertEqual(found.others.first?.title, "Yesterday Once More")
        let partial = CoverSearch.matchingArtists(CoverSearch.parseArtists(Data(yesterdayArtistSearchJSON.utf8)),
                                                  candidates: CoverSearch.artistCandidates(words))
        XCTAssertTrue(partial.contains { $0.name == "Once More" } && partial.allSatisfy(\.partial))
    }

    func testSingerPreferenceAndAlbumOrderAreSteady() {
        let found = CoverSearch.parseArtists(Data(carpentersArtistSearchJSON.utf8))
        let matches = CoverSearch.matchingArtists(found, candidates: CoverSearch.artistCandidates("Carpenters Yesterday Once More"))
        // The longest words first: "Carpenters" (10) before the two "Once More" bands, then by score.
        XCTAssertEqual(matches.first?.name, "Carpenters")
        XCTAssertEqual(matches.dropFirst().map(\.name), ["Once More", "Once More"])
        let t = { (id: String, type: String?, more: [String], year: String?) in
            CoverCandidate(id: id, title: id, artist: "A", year: year, primaryType: type, secondaryTypes: more)
        }
        let list = [t("c", "Single", [], "2000"), t("a", "Album", ["Compilation"], "2020"), t("b", "Album", [], nil),
                    t("d", "Album", [], "1999"), t("e", "EP", [], "2001"), t("f", nil, [], "2010")]
        XCTAssertEqual(CoverSearch.artistOrder(list).map(\.id), ["d", "b", "e", "c", "a", "f"])
        XCTAssertEqual(CoverSearch.artistOrder(list.reversed()).map(\.id), ["d", "b", "e", "c", "a", "f"])
        XCTAssertEqual(CoverSearch.rest(of: "Carpenters Yesterday, Once More", without: "Carpenters"), "yesterday once more")
        XCTAssertEqual(CoverSearch.rest(of: "ဖြူဖြူ ကျော်သိန်း", without: "ဖြူဖြူကျော်သိန်း"), "", "only the name")
    }

    func testLongSingerListsShowTwelveThenShowAll() {
        let albums = (0..<30).map { CoverCandidate(id: "a\($0)", title: "T\($0)", artist: "A") }
        let folded = CoverSearch.artistPreview(albums, hidden: [], expanded: false)
        XCTAssertEqual(folded.shown.map(\.id), (0..<12).map { "a\($0)" }, "the first 12, matching albums first")
        XCTAssertEqual(folded.total, 30)
        // Covers the archive doesn't have are not counted, and the next ones move up.
        let hidden: Set<String> = ["a0", "a5", "a29"]
        let fewer = CoverSearch.artistPreview(albums, hidden: hidden, expanded: false)
        XCTAssertEqual(fewer.total, 27, "Show All 27")
        XCTAssertEqual(fewer.shown.count, 12)
        XCTAssertFalse(fewer.shown.contains { hidden.contains($0.id) })
        XCTAssertEqual(fewer.shown.first?.id, "a1")
        let all = CoverSearch.artistPreview(albums, hidden: hidden, expanded: true)
        XCTAssertEqual(all.shown.count, 27)
        // Short lists have no button: everything shows.
        let short = CoverSearch.artistPreview(Array(albums.prefix(5)), hidden: [], expanded: false)
        XCTAssertEqual(short.shown.count, short.total)
    }

    func testPastedPictureAddressRules() {
        XCTAssertEqual(CoverSearch.pastedPictureURL(" https://example.com/a.jpg\n")?.absoluteString, "https://example.com/a.jpg")
        XCTAssertNil(CoverSearch.pastedPictureURL("http://example.com/a.jpg"), "https only")
        XCTAssertNil(CoverSearch.pastedPictureURL("file:///Users/me/a.jpg"))
        XCTAssertNil(CoverSearch.pastedPictureURL("https://"))
        XCTAssertNil(CoverSearch.pastedPictureURL("Yesterday Once More"))
        XCTAssertNil(CoverSearch.pastedPictureURL("https://a.com/1.jpg https://b.com/2.jpg"))
        XCTAssertNil(CoverSearch.pastedPictureURL(nil))
        XCTAssertTrue(CoverSearch.isPictureType("image/jpeg"))
        XCTAssertTrue(CoverSearch.isPictureType("IMAGE/PNG"))
        XCTAssertFalse(CoverSearch.isPictureType("text/html"))
        XCTAssertFalse(CoverSearch.isPictureType(nil))
    }

    func testSearchTheWebAddress() throws {
        let url = try XCTUnwrap(CoverSearch.webSearchURL(" ဝိုင်းစုခိုင်သိန်း "))
        XCTAssertTrue(url.absoluteString.hasPrefix("https://duckduckgo.com/?q=%"), url.absoluteString)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "q" }?.value, "ဝိုင်းစုခိုင်သိန်း album cover")
        XCTAssertEqual(items.first { $0.name == "iax" }?.value, "images")
        let odd = try XCTUnwrap(CoverSearch.webSearchURL("Simon & Garfunkel 1+1 #2"))
        XCTAssertTrue(odd.absoluteString.contains("%26") && odd.absoluteString.contains("%2B") && odd.absoluteString.contains("%23"),
                      odd.absoluteString)
        XCTAssertEqual(URLComponents(url: odd, resolvingAgainstBaseURL: false)?.queryItems?.first?.value,
                       "Simon & Garfunkel 1+1 #2 album cover")
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(CoverSearch.webSearchURL("")), resolvingAgainstBaseURL: false)?
            .queryItems?.first?.value, "album cover")
    }

    func testOnlyOneSidePanelInANarrowWindow() {
        typealias P = NowPlayingView
        var s = P.PanelState(equalizer: true)
        s = P.panels(s, toggling: .lyrics, wide: false)
        XCTAssertEqual(s, P.PanelState(lyrics: true))
        s = P.panels(s, toggling: .queue, wide: false)
        XCTAssertEqual(s, P.PanelState(queue: true))
        s = P.panels(s, toggling: .equalizer, wide: false)
        XCTAssertEqual(s, P.PanelState(equalizer: true))
        s = P.panels(s, toggling: .equalizer, wide: false)
        XCTAssertEqual(s, P.PanelState())
        // Wide: lyrics or the queue next to the Equalizer, never lyrics and queue together.
        var w = P.panels(P.PanelState(equalizer: true), toggling: .lyrics, wide: true)
        XCTAssertEqual(w, P.PanelState(lyrics: true, equalizer: true))
        w = P.panels(w, toggling: .queue, wide: true)
        XCTAssertEqual(w, P.PanelState(queue: true, equalizer: true))
        XCTAssertEqual(P.panels(w, toggling: .queue, forceOn: true, wide: true), w)
        // Narrowing the window keeps the one opened last.
        XCTAssertEqual(P.panels(w, fittedTo: false, last: .queue), P.PanelState(queue: true))
        XCTAssertEqual(P.panels(w, fittedTo: false, last: .equalizer), P.PanelState(equalizer: true))
        XCTAssertEqual(P.panels(w, fittedTo: true, last: .queue), w)
        XCTAssertEqual(P.panels(P.PanelState(lyrics: true), fittedTo: false, last: .equalizer), P.PanelState(lyrics: true))
    }

    func testLinkedFolderSongsNeverShowTheirInternalName() {
        let id = UUID().uuidString
        let top = coverTrack("ext:\(id)/song.flac", album: nil)
        XCTAssertEqual(top.displayAlbum, "Unknown Album")
        XCTAssertFalse(top.displayFolderPath.contains("ext:"))
        XCTAssertEqual(coverTrack("ext:\(id)/Sub/song.flac", album: nil).displayAlbum, "Sub")
        XCTAssertEqual(coverTrack("ext:\(id)/Sub/song.flac", album: nil).displayFolderPath, "Linked Folder/Sub")
        XCTAssertEqual(coverTrack("Artist/Album/song.flac", album: nil).displayAlbum, "Album")
        XCTAssertEqual(coverTrack("Artist/Album/song.flac", album: nil).displayFolderPath, "Artist/Album")
        // Saved covers for such songs keep their key.
        XCTAssertEqual(CoverStore.ownerKey(for: top), "song:ext:\(id)/song.flac")
        if let linked = ExternalFolderStore.shared.folders.first {
            let song = coverTrack("ext:\(linked.id.uuidString)/x.flac", album: nil)
            XCTAssertEqual(song.displayAlbum, linked.name)
            XCTAssertEqual(song.displayFolderPath, linked.name)
        }
    }

    func testBackgroundColoursKeepTextReadable() {
        typealias P = ArtworkPalette
        let white = P.RGB(1, 1, 1)
        for colour in [white, P.RGB(0.72, 0.72, 0.72), P.RGB(0.6, 0.6, 0.6), P.RGB(0.9, 0.7, 0.4)] {
            let out = P.readable(colour)
            XCTAssertGreaterThanOrEqual(P.contrast(white, out), 4.5, "\(colour)")
            let dimmed = out * 0.5 + white * 0.5
            XCTAssertGreaterThanOrEqual(P.contrast(dimmed, out), 3, "\(colour)")
            // Same hue: the channels keep their proportions.
            if colour.x > 0 {
                XCTAssertEqual(out.y / out.x, colour.y / colour.x, accuracy: 1e-9)
                XCTAssertEqual(out.z / out.x, colour.z / colour.x, accuracy: 1e-9)
            }
        }
        // A dark cover's colours are not changed.
        for dark in [P.RGB(0.1, 0.12, 0.2), P.RGB(0.3, 0.05, 0.1), P.RGB(0.14, 0.14, 0.14)] {
            XCTAssertEqual(P.readable(dark), dark)
        }
    }

    func testSongIdentitySentToOtherDevicesIgnoresTheCover() {
        var t = coverTrack("A/1.flac", album: "Album", artwork: "emb:1")
        let before = CompanionSyncService.trackHash(for: t)
        t.artworkKey = "own:2"
        XCTAssertEqual(CompanionSyncService.trackHash(for: t), before)
        let old = CompanionNowPlayingSnapshot(deviceName: "iPhone", trackHash: before, title: "t", artist: "a", album: "b",
                                              qualityLabel: "q", formatDetail: "f", routeSummary: "r", isPlaying: true,
                                              duration: 100, anchorPosition: 10, anchorTimestamp: 1000,
                                              shuffle: false, repeatMode: .off, artworkJPEG: Data([1, 2, 3]))
        var new = old
        new.artworkJPEG = Data([4, 5, 6])
        XCTAssertTrue(CompanionSyncService.shouldMutateRemoteSnapshot(previous: old, next: new, at: 1000))
        XCTAssertFalse(CompanionSyncService.shouldMutateRemoteSnapshot(previous: old, next: old, at: 1000))
    }
}


/// Build 22: cover search waits less; lyrics timing is easier and never loses work.
final class Build22Tests: XCTestCase {
    // MARK: Cover search

    func testCancelledSearchGivesItsMomentBack() async {
        let pacer = CoverSearch.Pacer(interval: 1.1)
        let now = Date()
        let first = await pacer.take(now: now)
        let second = await pacer.take(now: now)
        XCTAssertEqual(second.timeIntervalSince(first), 1.1, accuracy: 0.0001)
        // The second search was cancelled before its request went out.
        await pacer.giveBack(second)
        let third = await pacer.reserve(now: now)
        XCTAssertEqual(third, 1.1, accuracy: 0.0001, "waits only for the request that really went out")
        // Only the last moment can be given back: an older one would let two requests out together.
        let fourth = await pacer.take(now: now)
        await pacer.giveBack(first)
        let fifth = await pacer.reserve(now: now)
        XCTAssertEqual(fifth, fourth.timeIntervalSince(now) + 1.1, accuracy: 0.0001)
    }

    func testCancelledWaitDoesNotHoldThePacer() async throws {
        let pacer = CoverSearch.Pacer(interval: 0.5)
        _ = await pacer.reserve()                // a request that went out now
        let waiting = Task { try await pacer.wait() }   // would go out in 0.5 s
        try await Task.sleep(nanoseconds: 50_000_000)
        waiting.cancel()
        _ = try? await waiting.value
        let gap = await pacer.reserve()
        XCTAssertLessThan(gap, 0.5, "the cancelled wait's moment is free again")
    }

    func testGenericNamesAreNotSearched() {
        for name in ["Track 02", "02 Track 02", "Audio 1", "Unknown", "unknown artist", "07", "Track", "01 - Track 1",
                     "Unknown Album", "Untitled 3", "", "  "] {
            XCTAssertTrue(CoverSearch.isGenericName(name), name)
        }
        for name in ["Carpenters", "Yesterday Once More", "ဝိုင်းစုခိုင်သိန်း", "Adele 21", "宇多田ヒカル First Love",
                     "Track of Time"] {
            XCTAssertFalse(CoverSearch.isGenericName(name), name)
        }
        XCTAssertTrue(CoverSearch.isGenericName("1989"), "digits alone ask for a name")
    }

    func testSongsJoinBelowTheAlbumsAlreadyShown() async throws {
        let cache = MusicBrainzCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("mb-b22-\(UUID().uuidString)", isDirectory: true))
        let albumsJSON = #"{"release-groups":[{"id":"a1","title":"Blue Sky","score":100,"artist-credit":[{"name":"Aye"}]},{"id":"a2","title":"Blue Sky Again","score":90,"artist-credit":[{"name":"Bo"}]}]}"#
        let songsJSON = #"{"recordings":[{"id":"r1","title":"Blue Sky","score":100,"artist-credit":[{"name":"Cee"}],"releases":[{"id":"x","title":"Cee Hits","release-group":{"id":"s1","title":"Cee Hits"}}]}]}"#
        let fetch: CoverSearch.Fetch = { url in
            let s = url.absoluteString
            if s.contains("/artist/") { return Data(#"{"artists":[]}"#.utf8) }
            if s.contains("/release-group/") { return Data(albumsJSON.utf8) }
            return Data(songsJSON.utf8)
        }
        let early = EarlyBox()
        let step = try await CoverSearch.findArtist("Blue Sky", cache: cache, fetch: fetch)
        let final = try await CoverSearch.finish(step, cache: cache, fetch: fetch, onAlbums: { early.set($0) })
        let shown = try XCTUnwrap(early.value, "the albums are shown before the songs answer")
        XCTAssertEqual(shown.others.map(\.id), ["a1", "a2"])
        XCTAssertEqual(Array(final.others.map(\.id).prefix(shown.others.count)), shown.others.map(\.id),
                       "tiles already shown keep their places")
        XCTAssertTrue(final.others.map(\.id).contains("s1"), "the songs' albums join below")
        XCTAssertEqual(CoverSearch.stablyJoined(shown: shown.others, final: final.others.reversed()).map(\.id).prefix(2),
                       ["a1", "a2"])
    }

    // MARK: Paste clean-up

    func testCleanUpKeepsEveryLanguageAndRemovesWebLeftovers() {
        // Invented lines, not real lyrics.
        let pasted = "\u{FEFF}[Verse 1]\r\n"
            + "ငါ့ရဲ့ မနက်ခင်း လမ်းလေး   \r\n"
            + "ကြယ်\u{200C}လေး\u{200D} ၊ တိမ်လေး။\r\n"
            + "\r\n\r\n\r\n"
            + "Chorus:\n"
            + "朝の 光が 窓に\u{00A0}とどく\n"
            + "ฝนตก ที่ หน้าต่าง\n"
            + "Tom &amp; Jerry&#39;s <b>little</b> walk<br>Second &quot;part&quot;\n"
            + "(x2)\n"
            + "(Break my heart again)\n"
            + "https://example.com/lyrics/123\n"
            + "Written by Someone\n"
            + "Source: example\n"
            + "[00:12.50]Time stays\n"
            + "The last line here12Embed\n"
            + "Embed\n\n"
        let r = LyricsCleaner.clean(pasted)
        XCTAssertEqual(r.text, [
            "ငါ့ရဲ့ မနက်ခင်း လမ်းလေး",
            "ကြယ်\u{200C}လေး\u{200D} ၊ တိမ်လေး။",
            "",
            "朝の 光が 窓に とどく",
            "ฝนตก ที่ หน้าต่าง",
            "Tom & Jerry's little walk",
            "Second \"part\"",
            "(Break my heart again)",
            "[00:12.50]Time stays",
            "The last line here",
        ].joined(separator: "\n"))
        XCTAssertGreaterThan(r.changed, 8)
        // Burmese signs and joiners are kept exactly.
        XCTAssertTrue(r.text.unicodeScalars.contains("\u{200C}"))
        XCTAssertTrue(r.text.unicodeScalars.contains("\u{200D}"))
        // Clean text is left alone.
        let clean = "Line one\nလိုင်း နှစ်\n\n三行目"
        XCTAssertEqual(LyricsCleaner.clean(clean), LyricsCleaner.Result(text: clean, changed: 0))
        XCTAssertEqual(LyricsCleaner.decodingEntities("&#x1000;&#4096;&unknown; & ok"), "ကက&unknown; & ok")
    }

    func testLongLinesSplitOnlyAtPunctuation() {
        let english = "We walked along the quiet river, we counted every star; the night was long / and then the morning came"
        let split = LyricsCleaner.splitLongLines(english)
        XCTAssertEqual(split, "We walked along the quiet river, we counted every star;\nthe night was long\nand then the morning came")
        XCTAssertTrue(split.components(separatedBy: "\n").allSatisfy { $0.count <= LyricsCleaner.longLine })
        let burmese = "ငါတို့ လမ်းလျှောက်ကြတယ် မြစ်ကမ်းနားမှာ တိတ်တဆိတ်၊ ကြယ်တွေကို ရေတွက်ကြတယ် ညဟာ ရှည်လျားခဲ့တယ်။ နောက်တော့ မနက်ရောက်လာတယ်"
        let mm = LyricsCleaner.splitLongLines(burmese, limit: 20)
        XCTAssertGreaterThanOrEqual(mm.components(separatedBy: "\n").count, 3)
        XCTAssertTrue(mm.contains("တိတ်တဆိတ်၊\n"), "the mark stays at the end of its piece")
        XCTAssertEqual(mm.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "၊ ", with: "၊")
                         .replacingOccurrences(of: "။ ", with: "။"),
                       burmese.replacingOccurrences(of: "၊ ", with: "၊").replacingOccurrences(of: "။ ", with: "။"),
                       "no letter is lost")
        let japanese = String(repeating: "あ", count: 40) + "、" + String(repeating: "い", count: 30) + "。"
        XCTAssertEqual(LyricsCleaner.splitLongLines(japanese).components(separatedBy: "\n").count, 2)
        // No split mark, a timed line, a number with a comma, or a short line: unchanged.
        let noMark = String(repeating: "word ", count: 20)
        XCTAssertEqual(LyricsCleaner.splitLongLines(noMark), noMark)
        XCTAssertFalse(LyricsCleaner.hasLongLines(noMark))
        let timed = "[00:10.00]" + english
        XCTAssertEqual(LyricsCleaner.splitLongLines(timed), timed)
        XCTAssertEqual(LyricsCleaner.splitLongLines("1,000 miles"), "1,000 miles")
        XCTAssertTrue(LyricsCleaner.hasLongLines(english))
    }

    /// Burmese, Thai and Japanese lines are long at 32 letters seen (spaces not counted), Latin at 60.
    func testLongLinesCountWhatIsSeen() {
        let letters: (String) -> [Character] = { Array($0.filter { !$0.isWhitespace }) }
        XCTAssertEqual(LyricsCleaner.visibleLength("မြန်မာ စာ"), "မြန်မာစာ".count, "letters as Swift sees them, spaces not counted")
        XCTAssertLessThan(LyricsCleaner.visibleLength("မြန်မာ စာ"), "မြန်မာ စာ".unicodeScalars.count, "signs are not counted alone")
        // 56 letters with two ၊ marks: long for Burmese (it was not, counted against 60).
        let marked = "ငါတို့ အတူ လမ်းလျှောက်ကြမယ်၊ မြစ်ကမ်းနားအထိ ရောက်အောင် သွားကြမယ်၊ ကြယ်တွေကို ရေတွက်ကြမယ်။"
        XCTAssertEqual(LyricsCleaner.limit(for: marked), LyricsCleaner.longWideLine)
        XCTAssertTrue(LyricsCleaner.hasLongLines(marked))
        let split = LyricsCleaner.splitLongLines(marked).components(separatedBy: "\n")
        XCTAssertGreaterThan(split.count, 1)
        XCTAssertTrue(split.allSatisfy { LyricsCleaner.visibleLength($0) <= LyricsCleaner.longWideLine })
        XCTAssertTrue(split[0].hasSuffix("၊"), "split at the mark, which stays")
        XCTAssertEqual(letters(split.joined()), letters(marked), "no letter lost or cut")
        // No mark: split at the space nearest the middle, both parts at least 8 letters.
        let unmarked = "နေရောင်ခြည်လေး ဖြာကျလာတဲ့ မနက်ခင်းမှာ ငါတို့နှစ်ယောက် လမ်းလျှောက်ကြတယ် တောင်ကုန်းလေးဆီကို"
        let halves = LyricsCleaner.splitLongLines(unmarked).components(separatedBy: "\n")
        XCTAssertGreaterThan(halves.count, 1)
        XCTAssertTrue(halves.allSatisfy {
            (LyricsCleaner.shortestSpaceHalf...LyricsCleaner.longWideLine).contains(LyricsCleaner.visibleLength($0))
        })
        XCTAssertEqual(letters(halves.joined()), letters(unmarked))
        // A space only near the start: no part would keep 8 letters, so the line stays and is not offered.
        let edge = "ငါ " + String(repeating: "ကြယ်", count: 40)
        XCTAssertFalse(LyricsCleaner.hasLongLines(edge))
        XCTAssertEqual(LyricsCleaner.splitLongLines(edge), edge)
        // No mark and no space: never cut.
        let solid = String(repeating: "မြစ်", count: 40)
        XCTAssertEqual(LyricsCleaner.splitLongLines(solid), solid)
        // Thai splits at a space too.
        let thai = "พระอาทิตย์ส่องแสงยามเช้า นกน้อยร้องเพลงบนต้นไม้ใหญ่ เราเดินไปด้วยกันริมแม่น้ำ"
        let thaiSplit = LyricsCleaner.splitLongLines(thai).components(separatedBy: "\n")
        XCTAssertGreaterThan(thaiSplit.count, 1)
        XCTAssertEqual(letters(thaiSplit.joined()), letters(thai))
        // Japanese: long at 32, but only split at 、 。 (no spaces between words).
        let jp = String(repeating: "あ", count: 20) + "、" + String(repeating: "い", count: 20) + "。"
        XCTAssertEqual(LyricsCleaner.splitLongLines(jp).components(separatedBy: "\n").count, 2)
        XCTAssertFalse(LyricsCleaner.hasLongLines(String(repeating: "う", count: 40)))
        // Latin keeps 60: a 50-letter line with a comma stays.
        let english = "We walked along the river, and we counted stars there"
        XCTAssertLessThanOrEqual(LyricsCleaner.visibleLength(english), 60)
        XCTAssertFalse(LyricsCleaner.hasLongLines(english))
        // A timed Burmese line stays.
        XCTAssertEqual(LyricsCleaner.splitLongLines("[00:12.00]" + unmarked), "[00:12.00]" + unmarked)
    }

    /// The Sync window's keys, and that they come before a focused control's own use of Space, Return and arrows.
    func testSyncKeysActionsAndPriority() {
        XCTAssertEqual(SyncKey.action(for: .space, reviewing: false, started: false, playing: false), .begin)
        XCTAssertEqual(SyncKey.action(for: .returnKey, reviewing: false, started: false, playing: false), .begin)
        XCTAssertEqual(SyncKey.action(for: .space, reviewing: false, started: true, playing: true), .mark)
        XCTAssertEqual(SyncKey.action(for: .space, reviewing: false, started: false, playing: true), .mark,
                       "already playing: the first press marks")
        XCTAssertEqual(SyncKey.action(for: .returnKey, reviewing: false, started: true, playing: false), .mark)
        XCTAssertEqual(SyncKey.action(for: .space, reviewing: true, started: true, playing: true), .togglePlay)
        XCTAssertEqual(SyncKey.action(for: .delete, reviewing: false, started: true, playing: true), .undo)
        XCTAssertEqual(SyncKey.action(for: .delete, reviewing: true, started: true, playing: true), SyncKey.Action.none)
        XCTAssertEqual(SyncKey.action(for: .left, reviewing: false, started: true, playing: true), .skip(-3))
        XCTAssertEqual(SyncKey.action(for: .right, reviewing: true, started: true, playing: false), .skip(3))
        XCTAssertEqual(SyncKey.action(for: .p, reviewing: false, started: false, playing: false), .togglePlay)
        let commands = SyncKey.allCases.map(\.command)
        XCTAssertEqual(Set(commands.compactMap(\.input)).count, SyncKey.allCases.count, "one command per key")
        XCTAssertTrue(commands.allSatisfy { $0.wantsPriorityOverSystemBehavior && $0.modifierFlags.isEmpty })
        XCTAssertEqual(SyncKey.space.command.input, " ")
        XCTAssertEqual(SyncKey.returnKey.command.input, "\r")
    }

    // MARK: Drafts

    func testDraftRoundTripAndPartialSave() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("draft-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let draft = LyricsSyncDraft(items: [
            .init(text: "ပထမ လိုင်း", time: 1.5),
            .init(text: "", time: 4.0),
            .init(text: "Second line", time: nil),
            .init(text: "三行目", time: nil),
        ])
        draft.save(to: url)
        XCTAssertEqual(LyricsSyncDraft.load(from: url), draft)
        XCTAssertEqual(draft.lineCount, 3)
        XCTAssertEqual(draft.timedCount, 1)
        XCTAssertTrue(draft.hasProgress)
        XCTAssertFalse(draft.isComplete)
        XCTAssertNil(draft.lrc, "partly timed: nothing is written over the lyrics, no line is dropped")
        var done = draft
        done.items[2].time = 6
        done.items[3].time = 9.25
        XCTAssertEqual(done.lrc, "[00:01.50]ပထမ လိုင်း\n[00:04.00]\n[00:06.00]Second line\n[00:09.25]三行目")
        XCTAssertNil(LyricsSyncDraft.load(from: url.appendingPathExtension("none")))
    }

    func testDraftFileSitsNextToPastedLyricsAndGoesOnRemove() {
        let track = Track(relativePath: "Build22Tests/\(UUID().uuidString).flac", fileSize: 1, modified: Date(), duration: 60,
                          sampleRate: 44_100, bitDepth: 16, channels: 2, formatName: "FLAC")
        let draft = LyricsSyncDraft(items: [.init(text: "a", time: 1), .init(text: "b", time: nil)])
        draft.save(for: track)
        let url = LyricsSyncDraft.fileURL(cacheKey: OnlineLyrics.cacheKey(for: track))
        XCTAssertEqual(url.deletingLastPathComponent(), PastedLyrics.folder)
        XCTAssertEqual(LyricsSyncDraft.load(for: track), draft)
        LyricsSyncDraft.remove(for: track)
        XCTAssertNil(LyricsSyncDraft.load(for: track))
    }

    func testEditedTextKeepsTimesOfUnchangedLines() {
        let old: [LyricsSyncDraft.Item] = [
            .init(text: "one", time: 1), .init(text: "two", time: 2), .init(text: "", time: 2.5),
            .init(text: "three", time: 3), .init(text: "four", time: nil),
        ]
        // "two" changed, a line added, "four" kept.
        let edited = LyricsSyncDraft.reconcile(old, with: ["one", "two!", "new", "three", "four"])
        XCTAssertEqual(edited.map(\.text), ["one", "two!", "new", "three", "four"])
        XCTAssertEqual(edited.map(\.time), [1, nil, nil, 3, nil])
        // The gap stays after its line.
        let same = LyricsSyncDraft.reconcile(old, with: ["one", "two", "three", "four"])
        XCTAssertEqual(same.map(\.text), ["one", "two", "", "three", "four"])
        XCTAssertEqual(same.map(\.time), [1, 2, 2.5, 3, nil])
        // Repeated lines are matched in order, and times never go backwards.
        let chorus: [LyricsSyncDraft.Item] = [.init(text: "la", time: 5), .init(text: "x", time: 6), .init(text: "la", time: 7)]
        let moved = LyricsSyncDraft.reconcile(chorus, with: ["la", "la", "x"])
        XCTAssertEqual(moved.map(\.time), [5, 7, nil])
        XCTAssertTrue(LyricsSyncDraft.reconcile(old, with: []).isEmpty)
    }

    // MARK: Timing

    func testAudiblePositionTakesOffTheOutputDelayOnce() {
        XCTAssertEqual(PlayerController.audible(rendered: 10, latency: 0.25), 9.75, accuracy: 1e-9, "AirPods")
        XCTAssertEqual(PlayerController.audible(rendered: 10, latency: 0.005), 9.995, accuracy: 1e-9, "speaker")
        XCTAssertEqual(PlayerController.audible(rendered: 10, latency: 5), 9, accuracy: 1e-9, "at most 1 s")
        XCTAssertEqual(PlayerController.audible(rendered: 10, latency: -1), 10, "never ahead")
        XCTAssertEqual(PlayerController.audible(rendered: 0.1, latency: 0.3), 0, "never below 0")
        XCTAssertEqual(PlayerController.audible(rendered: 10, latency: .nan), 10)
    }

    func testSlowPlaybackTimesAreSongTimesForCueTracks() {
        let rate = 44_100.0
        // A CUE track starting 125.5 s into the album file.
        let start = SlowSyncPlayer.frame(forSongTime: 30, cueStart: 125.5, sampleRate: rate)
        XCTAssertEqual(start, AVAudioFramePosition(155.5 * rate))
        XCTAssertEqual(SlowSyncPlayer.songTime(segmentStart: start, played: 0, cueStart: 125.5, sampleRate: rate), 30, accuracy: 1e-6)
        // Two seconds of the file played (four seconds of real time at 0.5x): two seconds of song.
        XCTAssertEqual(SlowSyncPlayer.songTime(segmentStart: start, played: AVAudioFramePosition(2 * rate),
                                               cueStart: 125.5, sampleRate: rate), 32, accuracy: 1e-6)
        XCTAssertEqual(SlowSyncPlayer.songTime(segmentStart: 0, played: 100, cueStart: 0, sampleRate: 0), 0)
        // 0.2 s of output delay at half speed is 0.1 s of song.
        XCTAssertEqual(SlowSyncPlayer.audible(rendered: 32, latency: 0.2, rate: 0.5), 31.9, accuracy: 1e-9)
        XCTAssertEqual(SlowSyncPlayer.audible(rendered: 32, latency: 0.2, rate: 1), 31.8, accuracy: 1e-9)
    }
}

/// Holds the early (albums only) answer of a cover search for a test.
private final class EarlyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: CoverSearch.Results?
    var value: CoverSearch.Results? { lock.withLock { stored } }
    func set(_ r: CoverSearch.Results) { lock.withLock { stored = r } }
}


// MARK: - Build 23: reconnect, rejoin, synced-start barrier, liveness, local network block

/// Build 22's wire messages as they were, to check that build 23 messages still decode there and back.
private enum Build22DirectControl: Codable, Equatable {
    case pause
    case resume
    case seek(Double)
    case stop
    case startSynced(position: Double, atLocalEpoch: Double)
}

private enum Build22WireMessage: Codable, Equatable {
    case helloPeer(deviceName: String, kind: CompanionDeviceKind)
    case directControl(Build22DirectControl)
}

final class Build23ConnectionTests: XCTestCase {
    typealias S = CompanionSyncService

    // Wire compatibility with build 22

    func testBuild22HelloPeerWithoutReceiverIDDecodes() throws {
        let old = try JSONEncoder().encode(Build22WireMessage.helloPeer(deviceName: "Mac", kind: .mac))
        let decoded = try JSONDecoder().decode(CompanionWireMessage.self, from: old)
        XCTAssertEqual(decoded, .helloPeer(deviceName: "Mac", kind: .mac, receiverID: nil))
    }

    func testBuild23HelloPeerDecodesOnBuild22() throws {
        let new = try JSONEncoder().encode(CompanionWireMessage.helloPeer(deviceName: "Mac", kind: .mac, receiverID: "abc"))
        XCTAssertEqual(try JSONDecoder().decode(Build22WireMessage.self, from: new), .helloPeer(deviceName: "Mac", kind: .mac))
    }

    func testStartSyncedStreamIDIsOptionalBothWays() throws {
        let sid = UUID()
        let new = try JSONEncoder().encode(CompanionWireMessage.directControl(.startSynced(position: 12, atLocalEpoch: 99, streamID: sid)))
        XCTAssertEqual(try JSONDecoder().decode(Build22WireMessage.self, from: new),
                       .directControl(.startSynced(position: 12, atLocalEpoch: 99)))
        let old = try JSONEncoder().encode(Build22WireMessage.directControl(.startSynced(position: 12, atLocalEpoch: 99)))
        XCTAssertEqual(try JSONDecoder().decode(CompanionWireMessage.self, from: old),
                       .directControl(.startSynced(position: 12, atLocalEpoch: 99, streamID: nil)))
    }

    // Who is rejoined

    func testStableKeyUsesReceiverIDElseNameAndKind() {
        XCTAssertEqual(S.receiverStableKey(receiverID: "R1", name: "Mac", kind: .mac), "id:R1")
        XCTAssertEqual(S.receiverStableKey(receiverID: "R1", name: "Renamed", kind: .mac), "id:R1")
        XCTAssertEqual(S.receiverStableKey(receiverID: nil, name: "Mac", kind: .mac), "name:mac|Mac")
        XCTAssertEqual(S.receiverStableKey(receiverID: "", name: "iPad", kind: .ipad), "name:ipad|iPad")
        // The same device twice (old connection not yet closed) has one key: the old entry is replaced.
        XCTAssertEqual(S.receiverStableKey(receiverID: nil, name: "Mac", kind: .mac),
                       S.receiverStableKey(receiverID: nil, name: "Mac", kind: .mac))
        XCTAssertNotEqual(S.receiverStableKey(receiverID: nil, name: "Mac", kind: .mac),
                          S.receiverStableKey(receiverID: nil, name: "Mac", kind: .ipad))
    }

    func testPeerDropAction() {
        XCTAssertEqual(S.peerDropAction(wasTargeted: false, remainingActiveCount: 1, isStreaming: true), .forget)
        XCTAssertEqual(S.peerDropAction(wasTargeted: true, remainingActiveCount: 0, isStreaming: false), .forget)
        XCTAssertEqual(S.peerDropAction(wasTargeted: true, remainingActiveCount: 1, isStreaming: true), .rememberKeepGroup)
        // The only receiver: the phone waits the grace time, silent, instead of giving up at once.
        XCTAssertEqual(S.peerDropAction(wasTargeted: true, remainingActiveCount: 0, isStreaming: true), .rememberWithGrace)
        XCTAssertEqual(S.singleReceiverGraceSeconds, 15)
    }

    func testRejoinBookTimeLimitAndForget() {
        var book = CompanionRejoinBook()
        book.recordDrop(key: "id:A", name: "Mac", kind: .mac, at: 1000)
        XCTAssertTrue(book.shouldRejoin(key: "id:A", now: 1000 + 599, isStreaming: true))
        XCTAssertTrue(book.shouldRejoin(key: "id:A", now: 1000 + 600, isStreaming: true))
        XCTAssertFalse(book.shouldRejoin(key: "id:A", now: 1000 + 601, isStreaming: true), "10 min memory")
        XCTAssertFalse(book.shouldRejoin(key: "id:A", now: 1001, isStreaming: false), "never after Stop")
        XCTAssertFalse(book.shouldRejoin(key: "id:B", now: 1001, isStreaming: true), "never one that was not in the group")
        book.forget("id:A") // removed by the user, or switched to local music
        XCTAssertFalse(book.shouldRejoin(key: "id:A", now: 1001, isStreaming: true))

        book.recordDrop(key: "id:A", name: "Mac", kind: .mac, at: 1000)
        book.recordDrop(key: "id:B", name: "iPad", kind: .ipad, at: 1000)
        XCTAssertEqual(book.reconnecting(now: 1001).map(\.name), ["iPad", "Mac"])
        book.expire(now: 1000 + 601)
        XCTAssertTrue(book.members.isEmpty)

        book.recordDrop(key: "id:A", name: "Mac", kind: .mac, at: 1000)
        book.forgetAll() // the group was changed or stopped
        XCTAssertTrue(book.reconnecting(now: 1001).isEmpty)
    }

    // Synced-start barrier

    func testBarrierSlowReceiverReadyAfter12sStartsLate() {
        var b = CompanionSyncBarrier(streamID: UUID(), targets: ["A", "B"], position: 0)
        XCTAssertFalse(b.shouldFire(now: 0), "nobody ready: no start (it would play the old song)")
        b.markReady("A", at: 1)
        XCTAssertFalse(b.shouldFire(now: 10.9))
        XCTAssertTrue(b.shouldFire(now: 11), "10 s after the first one was ready")
        XCTAssertEqual(b.late, ["B"], "B (ready at 12 s) gets its own live start then")
    }

    func testBarrierSlowReceiverReadyAfter40s() {
        var b = CompanionSyncBarrier(streamID: UUID(), targets: ["A", "B"], position: 30)
        b.markReady("A", at: 2)
        XCTAssertTrue(b.shouldFire(now: 12))
        XCTAssertEqual(b.late, ["B"])
    }

    func testBarrierBothSlowStartsWhenAllReady() {
        var b = CompanionSyncBarrier(streamID: UUID(), targets: ["A", "B"], position: 0)
        XCTAssertFalse(b.shouldFire(now: 29), "both still loading after 29 s: wait, no fixed 10 s from the offer")
        b.markReady("A", at: 30)
        XCTAssertFalse(b.shouldFire(now: 35))
        b.markReady("B", at: 35)
        XCTAssertTrue(b.shouldFire(now: 35))
        XCTAssertTrue(b.late.isEmpty)
    }

    func testBarrierOneNeverReadyAndDrop() {
        var b = CompanionSyncBarrier(streamID: UUID(), targets: ["A", "B", "C"], position: 0)
        b.markReady("A", at: 5)
        b.markReady("B", at: 6)
        XCTAssertTrue(b.shouldFire(now: 15))
        XCTAssertEqual(b.late, ["C"])
        var d = CompanionSyncBarrier(streamID: UUID(), targets: ["A", "B"], position: 0)
        d.markReady("A", at: 5)
        d.remove("B") // dropped while loading
        XCTAssertTrue(d.shouldFire(now: 5))
        d.markReady("X", at: 5) // not a target
        XCTAssertFalse(d.ready.contains("X"))
    }

    func testStartForAnotherStreamIsIgnored() {
        let loaded = UUID(), other = UUID()
        // Song changed while the new file loads: a start for the new stream must not restart the old song.
        XCTAssertTrue(S.shouldIgnoreStartSynced(streamID: other, loadedStreamID: loaded, isReceivingNewFile: true))
        XCTAssertTrue(S.shouldIgnoreStartSynced(streamID: other, loadedStreamID: loaded, isReceivingNewFile: false))
        XCTAssertFalse(S.shouldIgnoreStartSynced(streamID: loaded, loadedStreamID: loaded, isReceivingNewFile: false))
        // Build 22 phone (no stream id): ignored only while a new file is arriving.
        XCTAssertTrue(S.shouldIgnoreStartSynced(streamID: nil, loadedStreamID: loaded, isReceivingNewFile: true))
        XCTAssertFalse(S.shouldIgnoreStartSynced(streamID: nil, loadedStreamID: loaded, isReceivingNewFile: false))
    }

    // A receiver that comes back still playing

    func testReturningReceiverAdoptsSameSong() {
        XCTAssertTrue(S.receiverAdoptsOffer(isPlayingDirectRemote: true, isPlaying: true, localTrackHash: "h", offerTrackHash: "h", hasCachedFile: true))
        XCTAssertFalse(S.receiverAdoptsOffer(isPlayingDirectRemote: true, isPlaying: true, localTrackHash: "h", offerTrackHash: "next", hasCachedFile: true),
                       "song changed while it was away: it takes the new song")
        XCTAssertFalse(S.receiverAdoptsOffer(isPlayingDirectRemote: true, isPlaying: false, localTrackHash: "h", offerTrackHash: "h", hasCachedFile: true),
                       "song ended while it was away")
        XCTAssertFalse(S.receiverAdoptsOffer(isPlayingDirectRemote: true, isPlaying: true, localTrackHash: "h", offerTrackHash: "h", hasCachedFile: false))
        XCTAssertFalse(S.needsResync(projectedPosition: 100.079, targetPosition: 100, tolerance: S.adoptToleranceSeconds))
        XCTAssertTrue(S.needsResync(projectedPosition: 100.081, targetPosition: 100, tolerance: S.adoptToleranceSeconds))
        XCTAssertTrue(S.needsResync(projectedPosition: 99.9, targetPosition: 100, tolerance: S.adoptToleranceSeconds))
    }

    func testSnapshotInTheGapDoesNotStopReceiver() {
        // Between hello and rejoin the phone's snapshot still says Hi-Res Direct (it waits for the receiver).
        XCTAssertEqual(S.snapshotReconciliationAction(isPlayingDirectRemote: true, isReceivingDirectStream: false,
                                                      localTrackHash: "h", localIsPlaying: true, snapshotTrackHash: "h",
                                                      snapshotIsDirectStream: true, snapshotIsPlaying: true), .none)
        // Song changed meanwhile: no stop either; the join offer brings the new song.
        XCTAssertEqual(S.snapshotReconciliationAction(isPlayingDirectRemote: true, isReceivingDirectStream: false,
                                                      localTrackHash: "h", localIsPlaying: true, snapshotTrackHash: "next",
                                                      snapshotIsDirectStream: true, snapshotIsPlaying: true), .none)
    }

    // Liveness

    func testHealthyConnectionIsNotReplacedByBrowseResults() {
        func replace(_ same: Bool, has: Bool = true, active: Bool, connected: Bool, last: Double) -> Bool {
            S.shouldReplaceClientConnection(sameEndpoint: same, hasConnection: has, connectionIsActive: active,
                                            isConnected: connected, lastActivityEpoch: last, nowEpoch: 1000, heartbeatSeconds: 30)
        }
        XCTAssertTrue(replace(false, has: false, active: false, connected: false, last: 0))
        XCTAssertFalse(replace(true, active: true, connected: true, last: 999))
        XCTAssertFalse(replace(false, active: true, connected: true, last: 995), "endpoint changed (new interface) but still heard: keep")
        XCTAssertTrue(replace(false, active: true, connected: true, last: 960), "silent past the heartbeat: replace")
        XCTAssertTrue(replace(false, active: false, connected: false, last: 0))
    }

    func testUploadProgressCountsAsActivity() {
        // A chunk sent at 995 keeps a peer last heard at 900 alive (the sender records chunk progress as activity).
        XCTAssertTrue(S.isHeartbeatTimedOut(lastActivityEpoch: 900, nowEpoch: 1000, timeoutSeconds: 30))
        XCTAssertFalse(S.isHeartbeatTimedOut(lastActivityEpoch: 995, nowEpoch: 1000, timeoutSeconds: 30))
    }

    func testProbeAnsweredAndTimes() {
        XCTAssertTrue(S.probeWasAnswered(lastActivityEpoch: 100.2, probeSentEpoch: 100))
        XCTAssertFalse(S.probeWasAnswered(lastActivityEpoch: 80, probeSentEpoch: 100))
        XCTAssertLessThan(S.probeHelloAfterSeconds, S.probeGiveUpAfterSeconds)
        XCTAssertEqual(S.probeGiveUpAfterSeconds, 5)
        XCTAssertEqual(S.streamingPingIntervalSeconds, 5)
        // A dead connection: 5 s pings, found by the 30 s heartbeat, well under 40 s.
        XCTAssertLessThan(S.heartbeatTimeoutSeconds + S.streamingPingIntervalSeconds, 40)
    }

    func testLocalNetworkDeniedDetection() {
        XCTAssertTrue(S.isLocalNetworkDenied(error: .dns(DNSServiceErrorType(-65570)), unsatisfiedReason: nil))
        XCTAssertTrue(S.isLocalNetworkDenied(error: nil, unsatisfiedReason: .localNetworkDenied))
        XCTAssertFalse(S.isLocalNetworkDenied(error: .posix(.ECONNRESET), unsatisfiedReason: nil))
        XCTAssertFalse(S.isLocalNetworkDenied(error: .dns(DNSServiceErrorType(-65537)), unsatisfiedReason: .notAvailable))
        XCTAssertTrue(S.localNetworkBlockedText(isMac: true).hasPrefix("macOS is blocking the local network for Apex Hi-Res Player."))
        XCTAssertTrue(S.localNetworkBlockedText(isMac: true).contains("System Settings > Privacy & Security > Local Network"))
        XCTAssertTrue(S.localNetworkBlockedText(isMac: false).contains("Settings > Privacy & Security > Local Network"))
    }

    // Build 29: the Mac tells "blocked" (or "may be blocked") apart from an iPhone that is just not there.

    func testLocalNetworkBlockFromCertainSignals() {
        // The system says so: blocked, even while still preparing and before Bonjour sees the iPhone.
        XCTAssertEqual(S.localNetworkBlock(connectionState: .preparing, secondsPreparing: 1, peerVisibleInBonjour: false,
                                           unsatisfiedReason: .localNetworkDenied), .certain)
        XCTAssertEqual(S.localNetworkBlock(connectionState: .waiting(.dns(DNSServiceErrorType(-65570))), secondsPreparing: 0,
                                           peerVisibleInBonjour: true, unsatisfiedReason: nil), .certain)
        XCTAssertEqual(S.localNetworkBlock(connectionState: .failed(.posix(.ECONNRESET)), secondsPreparing: 0,
                                           peerVisibleInBonjour: true, unsatisfiedReason: .localNetworkDenied), .certain)
        // Connected: never a block, whatever an older path said.
        XCTAssertEqual(S.localNetworkBlock(connectionState: .ready, secondsPreparing: 30, peerVisibleInBonjour: true,
                                           unsatisfiedReason: .localNetworkDenied), .none)
    }

    func testLocalNetworkBlockGuessOnlyWhenStuckPreparingWithIPhoneVisible() {
        let after = S.localNetworkGuessAfterSeconds
        XCTAssertEqual(after, 8)
        // Stuck in preparing while Bonjour sees the iPhone: macOS may be blocking.
        XCTAssertEqual(S.localNetworkBlock(connectionState: .preparing, secondsPreparing: after, peerVisibleInBonjour: true,
                                           unsatisfiedReason: nil), .probably)
        // Too early to say.
        XCTAssertEqual(S.localNetworkBlock(connectionState: .preparing, secondsPreparing: after - 0.1, peerVisibleInBonjour: true,
                                           unsatisfiedReason: nil), .none)
        // iPhone app closed or on another network: Bonjour no longer sees it, so no message.
        XCTAssertEqual(S.localNetworkBlock(connectionState: .preparing, secondsPreparing: 60, peerVisibleInBonjour: false,
                                           unsatisfiedReason: nil), .none)
        // An iPhone that is asleep or refuses answers with an error (waiting / failed), not an endless preparing.
        XCTAssertEqual(S.localNetworkBlock(connectionState: .waiting(.posix(.ETIMEDOUT)), secondsPreparing: 0,
                                           peerVisibleInBonjour: true, unsatisfiedReason: nil), .none)
        XCTAssertEqual(S.localNetworkBlock(connectionState: .failed(.posix(.ECONNREFUSED)), secondsPreparing: 0,
                                           peerVisibleInBonjour: true, unsatisfiedReason: nil), .none)
        XCTAssertEqual(S.localNetworkBlock(connectionState: .setup, secondsPreparing: 60, peerVisibleInBonjour: true,
                                           unsatisfiedReason: nil), .none)
    }

    func testLocalNetworkGuessNotAfterAConnectionSinceLaunch() {
        let after = S.localNetworkGuessAfterSeconds
        // Right after an install with a block: never connected since the app opened, so the guess still shows.
        XCTAssertEqual(S.localNetworkBlock(connectionState: .preparing, secondsPreparing: after, peerVisibleInBonjour: true,
                                           unsatisfiedReason: nil, connectedSinceLaunch: false), .probably)
        // Connected once, then the iPhone sleeps or drops off Wi-Fi but stays in Bonjour: no guess.
        XCTAssertEqual(S.localNetworkBlock(connectionState: .preparing, secondsPreparing: 60, peerVisibleInBonjour: true,
                                           unsatisfiedReason: nil, connectedSinceLaunch: true), .none)
        // The system's own word still counts after a connection (permission turned off later).
        XCTAssertEqual(S.localNetworkBlock(connectionState: .preparing, secondsPreparing: 1, peerVisibleInBonjour: true,
                                           unsatisfiedReason: .localNetworkDenied, connectedSinceLaunch: true), .certain)
        XCTAssertEqual(S.localNetworkBlock(connectionState: .waiting(.dns(DNSServiceErrorType(-65570))), secondsPreparing: 0,
                                           peerVisibleInBonjour: true, unsatisfiedReason: nil, connectedSinceLaunch: true), .certain)
    }

    func testMacLocalNetworkTextGivesTheStepThatWorks() {
        let certain = S.localNetworkBlockedText(isMac: true, certain: true)
        let guess = S.localNetworkBlockedText(isMac: true, certain: false)
        XCTAssertTrue(certain.hasPrefix("macOS is blocking the local network for Apex Hi-Res Player."))
        XCTAssertTrue(guess.hasPrefix("macOS may be blocking the local network for Apex Hi-Res Player."))
        for text in [certain, guess] {
            XCTAssertTrue(text.contains("System Settings > Privacy & Security > Local Network"), text)
            XCTAssertTrue(text.contains("turn Apex Hi-Res Player off and on again"), text)
            // Right even when the switch already shows on.
            XCTAssertTrue(text.contains("even if it is already on"), text)
        }
        // iPad keeps its line.
        XCTAssertEqual(S.localNetworkBlockedText(isMac: false, certain: false), S.localNetworkBlockedText(isMac: false))
    }

    func testReceiverSleepGuardOnlyWhilePlaying() {
        XCTAssertTrue(S.shouldHoldReceiverSleepGuard(isReceiver: true, isPlayingDirectRemote: true, isPlaying: true))
        XCTAssertFalse(S.shouldHoldReceiverSleepGuard(isReceiver: true, isPlayingDirectRemote: true, isPlaying: false))
        XCTAssertFalse(S.shouldHoldReceiverSleepGuard(isReceiver: true, isPlayingDirectRemote: false, isPlaying: true))
        XCTAssertFalse(S.shouldHoldReceiverSleepGuard(isReceiver: false, isPlayingDirectRemote: true, isPlaying: true))
    }
}

// MARK: - Build 23: Sync Lyrics audit

final class Build23LyricsSyncTests: XCTestCase {
    /// A 24-bit PCM WAV (WAVE_FORMAT_EXTENSIBLE with a speaker mask), any rate: AVAudioFile won't write above 192 kHz.
    private func writeWAV(channels: Int, rate: Int, seconds: Double) throws -> URL {
        let frames = Int(Double(rate) * seconds)
        var d = Data()
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        let block = channels * 3
        d.append(contentsOf: Array("RIFF".utf8)); u32(4 + 8 + 40 + 8 + frames * block)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(40)
        u16(0xFFFE); u16(channels); u32(rate); u32(rate * block); u16(block); u16(24)
        u16(22); u16(24); u32(channels == 6 ? 0x3F : (channels == 2 ? 0x3 : (1 << channels) - 1))
        d.append(contentsOf: [0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71])
        d.append(contentsOf: Array("data".utf8)); u32(frames * block)
        var pcm = [UInt8](repeating: 0, count: frames * block)
        for i in 0..<frames {
            let v = Int32(sin(Double(i) * 2 * .pi * 440 / Double(rate)) * 0.1 * 8_388_607)
            for c in 0..<channels {
                let o = i * block + c * 3
                pcm[o] = UInt8(truncatingIfNeeded: v); pcm[o + 1] = UInt8(truncatingIfNeeded: v >> 8); pcm[o + 2] = UInt8(truncatingIfNeeded: v >> 16)
            }
        }
        d.append(contentsOf: pcm)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("slow_\(channels)ch_\(rate).wav")
        try d.write(to: url)
        return url
    }

    /// The wiring of SlowSyncPlayer (file format into AVAudioUnitTimePitch, then the main mixer) at 0.5×, rendered
    /// offline: an Objective-C exception here would end the test run.
    private func renderSlow(_ url: URL) throws -> Float {
        let file = try AVAudioFile(forReading: url)
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let pitch = AVAudioUnitTimePitch()
        try engine.enableManualRenderingMode(.offline, format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!,
                                             maximumFrameCount: 4096)
        engine.attach(node)
        engine.attach(pitch)
        engine.connect(node, to: pitch, format: file.processingFormat)
        engine.connect(pitch, to: engine.mainMixerNode, format: file.processingFormat)
        pitch.rate = 0.5
        engine.prepare()
        try engine.start()
        node.scheduleFile(file, at: nil)
        node.play()
        let out = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
        var peak: Float = 0
        for _ in 0..<30 {
            guard try engine.renderOffline(4096, to: out) == .success else { break }
            for c in 0..<Int(out.format.channelCount) {
                for i in 0..<Int(out.frameLength) { peak = max(peak, abs(out.floatChannelData![c][i])) }
            }
        }
        engine.stop()
        return peak
    }

    func testSlowSpeedPlaysSixChannelAndAbove192kHz() throws {
        for (ch, rate) in [(2, 48_000), (6, 48_000), (2, 352_800), (6, 352_800), (2, 384_000)] {
            let url = try writeWAV(channels: ch, rate: rate, seconds: 1)
            defer { try? FileManager.default.removeItem(at: url) }
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.processingFormat.channelCount, AVAudioChannelCount(ch))
            XCTAssertEqual(file.processingFormat.sampleRate, Double(rate))
            XCTAssertGreaterThan(try renderSlow(url), 0.01, "\(ch) ch \(rate) Hz is heard at 0.5×")
        }
    }

    func testTimingNeedsThisSongsClock() {
        XCTAssertTrue(LyricsSyncView.hasThisSongsClock(slowActive: true, mainIsOnThisSong: false))
        XCTAssertTrue(LyricsSyncView.hasThisSongsClock(slowActive: false, mainIsOnThisSong: true))
        XCTAssertFalse(LyricsSyncView.hasThisSongsClock(slowActive: false, mainIsOnThisSong: false),
                       "main player went on to another song: Gap, Now, Undo, arrows and Play leave it alone")
    }

    func testKeysDoNothingWhileADialogIsOpen() {
        let view = SyncKeyCatcher.CatcherView()
        var got: [SyncKey] = []
        view.onKey = { got.append($0) }
        XCTAssertEqual(view.keyCommands?.count, SyncKey.allCases.count)
        view.isActive = false
        XCTAssertEqual(view.keyCommands?.count, 0, "Space and Return go to the dialog")
        XCTAssertFalse(view.canBecomeFirstResponder)
        view.pressed(SyncKey.space.command)
        XCTAssertTrue(got.isEmpty)
        view.isActive = true
        view.pressed(SyncKey.space.command)
        XCTAssertEqual(got, [.space])
    }
}

// MARK: - Build 23: loopback drop tests (real connection code, real NWConnections on 127.0.0.1)

/// A TCP relay on 127.0.0.1 between one receiver and the sender, so a test can cut the link (both sides see it
/// close, new connections are refused for a while) or make it slow.
private final class LoopProxy: @unchecked Sendable {
    private let queue = DispatchQueue(label: "test.loopproxy")
    private let targetPort: NWEndpoint.Port
    private var listener: NWListener?
    private var links: [(NWConnection, NWConnection)] = []
    /// Bytes a second from the sender to the receiver; nil = as fast as it goes.
    var bytesPerSecond: Double?
    private(set) var port: NWEndpoint.Port?

    init(targetPort: UInt16) {
        self.targetPort = NWEndpoint.Port(rawValue: targetPort)!
    }

    func start() async throws {
        try listen(on: port ?? .any)
        let deadline = Date().addingTimeInterval(5)
        while port == nil && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(port, "proxy listens")
    }

    private func listen(on p: NWEndpoint.Port) throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: p)
        l.stateUpdateHandler = { [weak self, weak l] state in
            if case .ready = state, let port = l?.port { self?.queue.async { self?.port = port } }
        }
        l.newConnectionHandler = { [weak self] inbound in self?.accept(inbound) }
        listener = l
        l.start(queue: queue)
    }

    private func accept(_ inbound: NWConnection) {
        let outbound = NWConnection(host: "127.0.0.1", port: targetPort, using: .tcp)
        links.append((inbound, outbound))
        inbound.start(queue: queue)
        outbound.start(queue: queue)
        pump(from: inbound, to: outbound, throttled: false)
        pump(from: outbound, to: inbound, throttled: true)
    }

    private func pump(from: NWConnection, to: NWConnection, throttled: Bool) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data, !data.isEmpty { to.send(content: data, completion: .contentProcessed { _ in }) }
            if done || error != nil {
                from.cancel()
                to.cancel()
                return
            }
            let delay = throttled ? (self.bytesPerSecond.map { Double(data?.count ?? 0) / $0 } ?? 0) : 0
            if delay > 0 {
                self.queue.asyncAfter(deadline: .now() + delay) { self.pump(from: from, to: to, throttled: throttled) }
            } else {
                self.pump(from: from, to: to, throttled: throttled)
            }
        }
    }

    /// Both ends see the link close, and connecting is refused for `seconds`.
    func cut(for seconds: Double) {
        queue.sync {
            listener?.cancel()
            listener = nil
            for (a, b) in links {
                a.cancel()
                b.cancel()
            }
            links = []
        }
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, let p = self.port else { return }
            try? self.listen(on: p)
        }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for (a, b) in links {
                a.cancel()
                b.cancel()
            }
            links = []
        }
    }
}

/// A Hi-Res Connect peer written in the test, speaking Build 22's messages (no receiver ID, no stream ID).
private final class Build22Peer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "test.build22peer")
    private let lock = NSLock()
    private var connection: NWConnection?
    private var buffer = Data()
    private var _messages: [CompanionWireMessage] = []
    private var _rawFrames: [Data] = []
    /// Receiver role: answer the sender like a Build 22 Mac (ready when the file is in, pongs).
    var actsAsReceiver = true

    var messages: [CompanionWireMessage] { lock.lock(); defer { lock.unlock() }; return _messages }
    var rawJSONFrames: [Data] { lock.lock(); defer { lock.unlock() }; return _rawFrames }
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return connection != nil }

    func connect(port: NWEndpoint.Port) {
        let conn = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if self.actsAsReceiver {
                    self.sendRaw(try! JSONEncoder().encode(Build22WireMessage.helloPeer(deviceName: "Old Mac", kind: .mac)))
                }
            case .failed, .cancelled:
                self.lock.lock()
                if self.connection === conn { self.connection = nil }
                self.lock.unlock()
            default: break
            }
        }
        lock.lock()
        connection = conn
        buffer = Data()
        lock.unlock()
        conn.start(queue: queue)
        receive(on: conn)
    }

    /// An accepted connection (sender role).
    func adopt(_ conn: NWConnection) {
        lock.lock()
        connection = conn
        buffer = Data()
        lock.unlock()
        conn.start(queue: queue)
        receive(on: conn)
    }

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 131_072) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.handle(data) }
            if done || error != nil {
                conn.cancel()
                return
            }
            self.receive(on: conn)
        }
    }

    private func handle(_ data: Data) {
        lock.lock()
        buffer.append(data)
        // Keep the raw JSON of each frame, to decode it the way Build 22 does.
        var copy = buffer
        var raws: [Data] = []
        while copy.count >= 4 {
            let len = Int(copy.prefix(4).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian })
            guard copy.count >= 4 + len else { break }
            let body = copy.subdata(in: copy.startIndex + 4 ..< copy.startIndex + 4 + len)
            if body.first != CompanionWireMessage.binaryAudioChunkTag { raws.append(body) }
            copy.removeSubrange(copy.startIndex ..< copy.startIndex + 4 + len)
        }
        let frames = CompanionWireMessage.extractWireFrames(from: &buffer)
        _rawFrames.append(contentsOf: raws)
        var replies: [CompanionWireMessage] = []
        for case .message(let m) in frames {
            _messages.append(m)
            guard actsAsReceiver else { continue }
            switch m {
            case .directStreamEnd(let sid): replies.append(.directStreamReady(sid))
            case .clockPing(let id, let epoch):
                replies.append(.clockPong(id: id, senderEpoch: epoch, receiverEpoch: Date().timeIntervalSince1970))
            default: break
            }
        }
        lock.unlock()
        for r in replies { send(r) }
    }

    func send(_ message: CompanionWireMessage) {
        sendFrame(try! CompanionWireMessage.encodeFrame(message))
    }

    func sendRaw(_ json: Data) {
        var len = UInt32(json.count).bigEndian
        var frame = Data(bytes: &len, count: 4)
        frame.append(json)
        sendFrame(frame)
    }

    func sendFrame(_ frame: Data) {
        lock.lock()
        let conn = connection
        lock.unlock()
        conn?.send(content: frame, completion: .contentProcessed { _ in })
    }

    func close() {
        lock.lock()
        let conn = connection
        connection = nil
        lock.unlock()
        conn?.cancel()
    }
}

private struct LoopbackTimeout: Error { let what: String }

private final class ConnectionCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

@MainActor
final class Build23LoopbackTests: XCTestCase {
    private struct Receiver {
        let service: CompanionSyncService
        let player: PlayerController
        let proxy: LoopProxy
        let name: String
    }

    private var sender: CompanionSyncService!
    private var phone: PlayerController!
    /// Build 31: the phone's identity and paired devices, in a test folder.
    private var phoneStore: CompanionTrustStore!
    private var receivers: [Receiver] = []
    private var files: [URL] = []
    private var cleanups: [() -> Void] = []

    override func setUp() async throws {
        phoneStore = testStore()
        sender = CompanionSyncService(loopback: .init(isReceiver: false, deviceName: "Test Phone", kind: .iphone,
                                                      trustStore: phoneStore))
        phone = PlayerController(settings: AppSettings.shared)
        phone.companionOverride = sender
        sender.startLoopback(player: phone)
        try await waitUntil(5, "sender listens") { self.sender.loopbackListenPort != nil }
    }

    override func tearDown() async throws {
        if phone.isPlaying { phone.pause() }
        for r in receivers {
            r.player.stopDirectRemotePlayback()
            r.service.stopLoopback()
            r.proxy.stop()
        }
        sender.stopLoopback()
        cleanups.forEach { $0() }
        for f in files { try? FileManager.default.removeItem(at: f) }
        receivers = []
        try await Task.sleep(for: .milliseconds(300))
    }

    // MARK: Helpers

    private func testStore() -> CompanionTrustStore {
        let store = CompanionTrustStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("hrc-loopback-\(UUID().uuidString)", isDirectory: true))
        cleanups.append { store.eraseForTests() }
        return store
    }

    /// Paired before the test, as after a pairing: each side trusts the other's identity.
    private func pretrust(_ receiver: CompanionTrustStore, name: String, id: String?) throws {
        let receiverKey = try receiver.identityKey().publicKey.rawRepresentation
        let phoneKey = try phoneStore.identityKey().publicKey.rawRepresentation
        phoneStore.trust(CompanionTrustedDevice(publicKey: receiverKey, name: name, kind: .mac, receiverID: id, pairedAt: Date()))
        receiver.trust(CompanionTrustedDevice(publicKey: phoneKey, name: "Test Phone", kind: .iphone, receiverID: nil, pairedAt: Date()))
    }

    private func waitUntil(_ seconds: Double, _ what: @autoclosure () -> String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out after \(Int(seconds)) s: \(what())")
                throw LoopbackTimeout(what: what())
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func pause(_ seconds: Double) async throws { try await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }

    /// A silent 16-bit stereo 44.1 kHz WAV in the library folder.
    private func song(_ title: String, seconds: Double) throws -> Track {
        let rate = 44_100, frames = Int(Double(rate) * seconds), block = 4
        var d = Data()
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + frames * block)
        d.append(contentsOf: Array("WAVE".utf8)); d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1); u16(2); u32(rate); u32(rate * block); u16(block); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(frames * block)
        d.append(Data(count: frames * block))
        let rel = "__loopback_test__/\(title.replacingOccurrences(of: " ", with: "_"))_\(UUID().uuidString.prefix(6)).wav"
        let url = LibraryStore.musicRoot.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try d.write(to: url)
        files.append(url)
        return Track(relativePath: rel, fileSize: Int64(d.count), modified: Date(), title: title, artist: "Test",
                     duration: seconds, sampleRate: Double(rate), bitDepth: 16, channels: 2, formatName: "WAV")
    }

    @discardableResult
    private func addReceiver(_ name: String, id: String?, paired: Bool = true, store: CompanionTrustStore? = nil,
                             proxy existing: LoopProxy? = nil, waitForLink: Bool = true) async throws -> Receiver {
        let proxy: LoopProxy
        if let existing {
            proxy = existing
        } else {
            proxy = LoopProxy(targetPort: sender.loopbackListenPort!)
            try await proxy.start()
        }
        let trust = store ?? testStore()
        if paired { try pretrust(trust, name: name, id: id) }
        let service = CompanionSyncService(loopback: .init(
            isReceiver: true, deviceName: name, kind: .mac, receiverID: id,
            senderEndpoint: .hostPort(host: "127.0.0.1", port: proxy.port!),
            cacheFilePrefix: "\(name.replacingOccurrences(of: " ", with: "_"))-",
            trustStore: trust
        ))
        let player = PlayerController(settings: AppSettings.shared)
        player.companionOverride = service
        service.startLoopback(player: player)
        let r = Receiver(service: service, player: player, proxy: proxy, name: name)
        receivers.append(r)
        guard waitForLink else { return r }
        try await waitUntil(10, "\(name) connected") {
            service.isConnectedToPeer && self.sender.connectedReceivers.contains { $0.name == name }
        }
        return r
    }

    private func peerID(_ name: String) -> String? { sender.connectedReceivers.first { $0.name == name }?.id }
    private func listed(_ name: String) -> Int { sender.connectedReceivers.filter { $0.name == name }.count }

    private func isPlaying(_ r: Receiver, _ title: String) -> Bool {
        r.player.isPlayingDirectRemote && r.player.isPlaying && r.player.current?.track.title == title
    }

    /// Plays `songs` on the phone and streams them to every connected receiver.
    private func streamToAll(_ songs: [Track]) async throws {
        phone.play(songs)
        try await waitUntil(5, "phone playing") { self.phone.isPlaying }
        phone.setDirectTargets(Set(sender.connectedReceivers.map(\.id)))
    }

    private func gap(_ a: Receiver, _ b: Receiver) -> Double { abs(a.player.exactPosition - b.player.exactPosition) }

    /// Seeks close to the end on all, then waits for every receiver to play `next`.
    private func moveToNextSong(_ next: String, timeout: Double = 20) async throws {
        phone.seek(to: max(0, phone.duration - 2))
        try await waitUntil(timeout, "all on \(next)") { self.receivers.allSatisfy { self.isPlaying($0, next) } }
    }

    // MARK: (a) and (b): one of two receivers is cut in mid-song

    private func runCutOneOfTwo(cutSeconds: Double) async throws {
        let a = try await addReceiver("Mac A", id: "A-1")
        let b = try await addReceiver("Mac B", id: "B-1")
        try await streamToAll([try song("Song 1", seconds: 60), try song("Song 2", seconds: 30)])
        try await waitUntil(25, "both play Song 1") { self.isPlaying(a, "Song 1") && self.isPlaying(b, "Song 1") }
        try await pause(1)
        XCTAssertLessThan(gap(a, b), 0.15, "in sync before the cut")
        let streamBefore = a.player.directRemoteStreamID
        let posBefore = a.player.exactPosition

        a.proxy.cut(for: cutSeconds)
        try await waitUntil(10, "phone sees A drop and remembers it") {
            self.sender.reconnectingReceivers.contains { $0.name == "Mac A" }
        }
        try await pause(min(cutSeconds, 3))
        XCTAssertTrue(isPlaying(a, "Song 1"), "A plays on while it is away")
        XCTAssertGreaterThan(a.player.exactPosition, posBefore + min(cutSeconds, 3) - 0.5, "A's song keeps moving")
        XCTAssertTrue(isPlaying(b, "Song 1"), "B is not disturbed")

        try await waitUntil(cutSeconds + 25, "A back in the group") {
            self.sender.connectedReceivers.contains { $0.name == "Mac A" }
                && self.peerID("Mac A").map { self.sender.activeDirectPeerIDs.contains($0) } == true
                && a.player.directRemoteStreamID != streamBefore
        }
        XCTAssertEqual(listed("Mac A"), 1, "listed once")
        XCTAssertTrue(sender.reconnectingReceivers.isEmpty)
        try await pause(2)
        XCTAssertTrue(isPlaying(a, "Song 1"), "A did not stop")
        XCTAssertGreaterThan(a.player.exactPosition, posBefore + cutSeconds - 1, "A was not sent back in the song")
        XCTAssertLessThan(gap(a, b), 0.15, "A and B in sync again")

        try await moveToNextSong("Song 2")
        try await pause(1)
        XCTAssertLessThan(gap(a, b), 0.15, "next song together")
    }

    func testA_OneOfTwoCutFor2sPlaysOnAndRejoins() async throws { try await runCutOneOfTwo(cutSeconds: 2) }

    func testB_OneOfTwoCutFor20sPlaysOnAndRejoins() async throws { try await runCutOneOfTwo(cutSeconds: 20) }

    // MARK: (c) removed while away, (d) Stop while away

    func testC_RemovedWhileAwayDoesNotComeBack() async throws {
        let a = try await addReceiver("Mac A", id: "A-1")
        let b = try await addReceiver("Mac B", id: "B-1")
        try await streamToAll([try song("Song 1", seconds: 60)])
        try await waitUntil(25, "both play") { self.isPlaying(a, "Song 1") && self.isPlaying(b, "Song 1") }
        a.proxy.cut(for: 12)
        try await waitUntil(10, "A remembered") { self.sender.reconnectingReceivers.contains { $0.name == "Mac A" } }
        let key = sender.reconnectingReceivers.first { $0.name == "Mac A" }!.id
        sender.forgetReconnectingReceiver(key)   // the user taps "Mac A is reconnecting…"
        XCTAssertTrue(sender.reconnectingReceivers.isEmpty)
        try await waitUntil(40, "A connected again") { self.listed("Mac A") == 1 && a.service.isConnectedToPeer }
        try await waitUntil(8, "A stops: it is not in the group any more") { !a.player.isPlayingDirectRemote }
        XCTAssertFalse(peerID("Mac A").map { sender.activeDirectPeerIDs.contains($0) } ?? true)
        XCTAssertTrue(isPlaying(b, "Song 1"), "B goes on")
    }

    func testD_StopWhileAwayDoesNotComeBack() async throws {
        let a = try await addReceiver("Mac A", id: "A-1")
        let b = try await addReceiver("Mac B", id: "B-1")
        try await streamToAll([try song("Song 1", seconds: 60)])
        try await waitUntil(25, "both play") { self.isPlaying(a, "Song 1") && self.isPlaying(b, "Song 1") }
        a.proxy.cut(for: 12)
        try await waitUntil(10, "A remembered") { self.sender.reconnectingReceivers.contains { $0.name == "Mac A" } }
        phone.setDirectMacOutput(false)          // Hi-Res Direct off on the phone
        try await waitUntil(8, "B stops") { !b.player.isPlayingDirectRemote }
        XCTAssertTrue(sender.reconnectingReceivers.isEmpty, "nobody to bring back after Stop")
        XCTAssertTrue(isPlaying(a, "Song 1"), "A, still away, plays on for now")
        try await waitUntil(40, "A connected again") { self.listed("Mac A") == 1 && a.service.isConnectedToPeer }
        try await waitUntil(8, "A stops too") { !a.player.isPlayingDirectRemote }
        XCTAssertTrue(sender.activeDirectPeerIDs.isEmpty)
        if phone.isPlaying { phone.pause() }
    }

    // MARK: (e) the only receiver is cut

    func testE1_SingleReceiverCutFor2sPlaysOnPhoneSilent() async throws {
        let a = try await addReceiver("Mac A", id: "A-1")
        try await streamToAll([try song("Song 1", seconds: 60)])
        try await waitUntil(25, "A plays") { self.isPlaying(a, "Song 1") }
        let streamBefore = a.player.directRemoteStreamID
        let posBefore = a.player.exactPosition
        a.proxy.cut(for: 2)
        try await waitUntil(10, "phone waits for A") { self.sender.isAwaitingDroppedReceiver }
        XCTAssertTrue(phone.isDirectMacOutput, "phone stays on Hi-Res Direct, silent")
        XCTAssertTrue(isPlaying(a, "Song 1"), "A plays on")
        try await waitUntil(20, "A back") {
            self.peerID("Mac A").map { self.sender.activeDirectPeerIDs.contains($0) } == true
                && a.player.directRemoteStreamID != streamBefore
        }
        XCTAssertFalse(sender.isAwaitingDroppedReceiver)
        XCTAssertTrue(phone.isDirectMacOutput)
        try await pause(2)
        XCTAssertTrue(isPlaying(a, "Song 1"))
        XCTAssertGreaterThan(a.player.exactPosition, posBefore + 2, "not sent back in the song")
    }

    /// Past the 15 s grace the phone gives up (silent); the receiver plays on until it is back, then stops.
    func testE2_SingleReceiverCutFor20sPhoneGivesUp() async throws {
        let a = try await addReceiver("Mac A", id: "A-1")
        try await streamToAll([try song("Song 1", seconds: 60)])
        try await waitUntil(25, "A plays") { self.isPlaying(a, "Song 1") }
        a.proxy.cut(for: 20)
        try await waitUntil(10, "phone waits") { self.sender.isAwaitingDroppedReceiver }
        try await waitUntil(20, "phone gives up after 15 s") { !self.sender.isAwaitingDroppedReceiver }
        XCTAssertFalse(phone.isDirectMacOutput)
        XCTAssertFalse(phone.isPlaying, "the phone does not start sounding")
        XCTAssertTrue(isPlaying(a, "Song 1"), "A still plays on while away")
        try await waitUntil(40, "A connected again") { self.listed("Mac A") == 1 && a.service.isConnectedToPeer }
        try await waitUntil(8, "A stops: the phone left Hi-Res Direct") { !a.player.isPlayingDirectRemote }
    }

    // MARK: (f) a slow receiver joins late; (h) Play after a synced start that fired while paused

    /// The upload goes to all receivers chunk by chunk together (Build 22 design, unchanged), so a slow link
    /// slows the whole group: nobody is left paused, and both start together when the file is in.
    func testF_SlowReceiverGroupStartsTogether() async throws {
        let a = try await addReceiver("Mac A", id: "A-1")
        let b = try await addReceiver("Mac B", id: "B-1")
        b.proxy.bytesPerSecond = 400_000                    // 5.3 MB in about 13 s
        let began = Date()
        try await streamToAll([try song("Song 1", seconds: 30)])
        try await pause(3)
        XCTAssertTrue(a.service.isReceivingDirectStream && b.service.isReceivingDirectStream, "both still loading")
        XCTAssertFalse(a.player.isPlaying || b.player.isPlaying)
        try await waitUntil(45, "both play") { self.isPlaying(a, "Song 1") && self.isPlaying(b, "Song 1") }
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 8, "the slow link set the pace")
        try await pause(1.5)
        XCTAssertLessThan(gap(a, b), 0.15, "in sync")
    }

    func testH_PlayAfterStartFiredWhilePausedStartsTogether() async throws {
        let a = try await addReceiver("Mac A", id: "A-1")
        let b = try await addReceiver("Mac B", id: "B-1")
        b.proxy.bytesPerSecond = 250_000
        try await streamToAll([try song("Song 1", seconds: 30)])
        try await pause(0.5)
        phone.pause()
        try await waitUntil(30, "A loaded") { a.player.isPlayingDirectRemote && a.player.current?.track.title == "Song 1" }
        try await pause(12)                                   // the start fires (paused): nobody starts
        XCTAssertFalse(a.player.isPlaying)
        try await waitUntil(40, "B loaded") { b.player.isPlayingDirectRemote && b.player.current?.track.title == "Song 1" }
        try await pause(1)
        XCTAssertFalse(b.player.isPlaying)
        phone.resume()
        try await waitUntil(5, "both play") { self.isPlaying(a, "Song 1") && self.isPlaying(b, "Song 1") }
        try await pause(1.5)
        XCTAssertLessThan(gap(a, b), 0.15, "started together")
    }

    // MARK: (g) Build 30 and older peers are refused cleanly (Build 31)

    func testG1_OldReceiverIsHeldQuietlyAndGetsNothing() async throws {
        let a = try await addReceiver("Mac A", id: "A-1")
        let proxy = LoopProxy(targetPort: sender.loopbackListenPort!)
        try await proxy.start()
        cleanups.append { proxy.stop() }
        let old = Build22Peer()
        cleanups.append { old.close() }
        old.connect(port: proxy.port!)
        try await waitUntil(10, "the phone says the old Mac needs the update") { self.sender.outdatedPeerNames == ["Old Mac"] }
        XCTAssertEqual(listed("Old Mac"), 0, "not listed")
        try await streamToAll([try song("Song 1", seconds: 60)])
        try await waitUntil(30, "A plays") { self.isPlaying(a, "Song 1") }
        try await pause(1)
        XCTAssertTrue(old.messages.isEmpty, "nothing was sent to the old app: \(old.messages)")
        XCTAssertTrue(old.isOpen, "held open, so it doesn't reconnect again and again")
        XCTAssertTrue(CompanionSyncService.outdatedText(name: "Old Mac", otherIsPhone: false).contains("Update it"))
    }

    func testG2_NewReceiverRefusesAnOldIPhoneWithoutAReconnectStorm() async throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let listener = try NWListener(using: params)
        let old = Build22Peer()
        old.actsAsReceiver = false
        let accepted = ConnectionCount()
        listener.newConnectionHandler = { conn in
            accepted.add()
            old.adopt(conn)
        }
        let q = DispatchQueue(label: "test.oldsender")
        listener.start(queue: q)
        cleanups.append { listener.cancel(); old.close() }
        try await waitUntil(5, "old sender listens") { listener.state == .ready && (listener.port?.rawValue ?? 0) != 0 }

        let store = testStore()
        let service = CompanionSyncService(loopback: .init(
            isReceiver: true, deviceName: "Mac A", kind: .mac, receiverID: "A-1",
            senderEndpoint: .hostPort(host: "127.0.0.1", port: listener.port!), cacheFilePrefix: "G2-", trustStore: store))
        let player = PlayerController(settings: AppSettings.shared)
        player.companionOverride = service
        service.startLoopback(player: player)
        cleanups.append { player.stopDirectRemotePlayback(); service.stopLoopback() }
        try await waitUntil(10, "the receiver's first handshake message arrived") { !old.rawJSONFrames.isEmpty }
        XCTAssertFalse(old.rawJSONFrames.contains { String(decoding: $0, as: UTF8.self).contains("helloPeer") },
                       "no hello in clear to an old iPhone")
        old.send(.hello(deviceName: "Old iPhone"))           // an old iPhone answers in plain JSON
        try await waitUntil(5, "plain message about the update") {
            service.pairingNotice?.contains("older Apex Hi-Res Player") == true
        }
        XCTAssertFalse(service.isConnectedToPeer)
        try await pause(6)
        XCTAssertEqual(accepted.value, 1, "no reconnect storm")
    }

    // MARK: (p) Build 31 pairing over the loopback

    func testP1_UnknownReceiverGetsNoSnapshotAndIsNotObeyed() async throws {
        let a = try await addReceiver("Mac A", id: "A-1", paired: false, waitForLink: false)
        try await waitUntil(10, "turned away") { a.service.pairingNotice != nil }
        XCTAssertTrue(a.service.pairingNotice?.contains("Pair…") == true, a.service.pairingNotice ?? "")
        XCTAssertEqual(listed("Mac A"), 0)
        phone.play([try song("Song 1", seconds: 30)])
        try await waitUntil(5, "phone playing") { self.phone.isPlaying }
        try await pause(2)
        XCTAssertNil(a.service.remoteSnapshot, "no snapshot for an unknown device")
        XCTAssertFalse(a.service.isConnectedToPeer)
        a.service.sendRemoteCommand(.enableDirectHiRes(true))
        try await pause(1)
        XCTAssertFalse(phone.isDirectMacOutput, "its commands do nothing")
        XCTAssertNil(sender.pairingPrompt, "the iPhone is not asked by itself")
    }

    func testP2_PairWithTheSameCodeThenReconnectWithoutAQuestion() async throws {
        let store = testStore()
        let a = try await addReceiver("Mac A", id: "A-1", paired: false, store: store, waitForLink: false)
        try await waitUntil(10, "turned away") { a.service.pairingNotice != nil }

        // Hi-Res Connect closed on the iPhone: no pairing.
        a.service.pair(withPhone: "loopback")
        try await waitUntil(10, "asked to open Hi-Res Connect") {
            a.service.pairingNotice?.hasPrefix("Open Hi-Res Connect") == true
        }
        XCTAssertNil(sender.pairingPrompt)

        sender.setPairingWindowOpen(true)
        a.service.pair(withPhone: "loopback")
        try await waitUntil(10, "code on both") { a.service.pairingPrompt != nil && self.sender.pairingPrompt != nil }
        XCTAssertEqual(a.service.pairingPrompt?.code, sender.pairingPrompt?.code, "the same code on both screens")
        XCTAssertEqual(sender.pairingPrompt?.name, "Mac A")
        XCTAssertEqual(a.service.pairingPrompt?.name, "Test Phone")
        a.service.confirmPairing()
        try await waitUntil(5, "the phone sees the other confirmation") { self.sender.pairingPrompt?.peerConfirmed == true }
        XCTAssertFalse(a.service.isConnectedToPeer, "not before both confirmed")
        sender.confirmPairing()
        try await waitUntil(10, "linked") { a.service.isConnectedToPeer && self.listed("Mac A") == 1 }
        XCTAssertEqual(sender.pairedDevices.map(\.name), ["Mac A"])
        XCTAssertEqual(a.service.pairedDevices.map(\.name), ["Test Phone"])
        XCTAssertNil(sender.pairingPrompt)
        XCTAssertNil(a.service.pairingPrompt)

        // The receiver app restarts: it connects again without a question.
        sender.setPairingWindowOpen(false)
        a.service.stopLoopback()
        try await waitUntil(10, "gone") { self.listed("Mac A") == 0 }
        let again = try await addReceiver("Mac A", id: "A-1", paired: false, store: store, proxy: a.proxy)
        XCTAssertTrue(again.service.isConnectedToPeer)
        XCTAssertNil(again.service.pairingPrompt)
        XCTAssertNil(sender.pairingPrompt)
    }

    func testP3_DeclineLeavesNoTrust() async throws {
        let a = try await addReceiver("Mac A", id: "A-1", paired: false, waitForLink: false)
        try await waitUntil(10, "turned away") { a.service.pairingNotice != nil }
        sender.setPairingWindowOpen(true)
        a.service.pair(withPhone: "loopback")
        try await waitUntil(10, "code on both") { a.service.pairingPrompt != nil && self.sender.pairingPrompt != nil }
        a.service.confirmPairing()
        sender.declinePairing()
        try await waitUntil(5, "told") { a.service.pairingNotice?.contains("didn't pair") == true }
        XCTAssertNil(a.service.pairingPrompt)
        XCTAssertTrue(sender.pairedDevices.isEmpty)
        XCTAssertTrue(a.service.pairedDevices.isEmpty)
        try await pause(3)
        XCTAssertFalse(a.service.isConnectedToPeer)
        XCTAssertEqual(listed("Mac A"), 0)
    }

    func testP4_RemovingAPairedDeviceCutsTheLinkAndItStaysOut() async throws {
        let a = try await addReceiver("Mac A", id: "A-1")
        let b = try await addReceiver("Mac B", id: "B-1")
        try await streamToAll([try song("Song 1", seconds: 60)])
        try await waitUntil(25, "both play") { self.isPlaying(a, "Song 1") && self.isPlaying(b, "Song 1") }
        let fingerprint = try XCTUnwrap(phoneStore.trustedDevices.first { $0.name == "Mac A" }?.fingerprint)
        sender.removePairedDevice(fingerprint)
        try await waitUntil(5, "A cut off") { self.listed("Mac A") == 0 && !a.service.isConnectedToPeer }
        try await waitUntil(8, "A stops") { !a.player.isPlayingDirectRemote }
        try await waitUntil(10, "A forgets the phone too, so Pair… shows again") { a.service.pairedDevices.isEmpty }
        try await pause(5)
        XCTAssertFalse(a.service.isConnectedToPeer, "it stays out")
        XCTAssertEqual(listed("Mac A"), 0)
        XCTAssertTrue(isPlaying(b, "Song 1"), "B goes on")
    }

    // MARK: (q) Build 32: a Pair… tap always ends in an answer

    func testQ1_DoubleTapIsIgnoredAndConnectingEndsOnTheAnswer() async throws {
        let a = try await addReceiver("Mac A", id: "A-1", paired: false, waitForLink: false)
        try await waitUntil(10, "turned away") { a.service.pairingNotice != nil }

        // Hi-Res Connect closed on the iPhone: "Connecting…", then the refusal ends it.
        XCTAssertEqual(a.service.pair(withPhone: "loopback"), .started)
        XCTAssertEqual(a.service.pairingStartPhoneID, "loopback")
        XCTAssertEqual(a.service.pair(withPhone: "loopback"), .alreadyPairing, "a second tap changes nothing")
        try await waitUntil(10, "refused") { a.service.pairingNotice?.hasPrefix("Open Hi-Res Connect") == true }
        XCTAssertNil(a.service.pairingStartPhoneID, "Pair… shows again")

        // Open: "Connecting…" ends when the code is shown.
        sender.setPairingWindowOpen(true)
        XCTAssertEqual(a.service.pair(withPhone: "loopback"), .started)
        try await waitUntil(10, "code on both") { a.service.pairingPrompt != nil && self.sender.pairingPrompt != nil }
        XCTAssertNil(a.service.pairingStartPhoneID)
        XCTAssertEqual(a.service.pair(withPhone: "loopback"), .alreadyPairing, "not while the code is on screen")
        a.service.declinePairing()
    }

    func testQ2_NoAnswerEndsConnectingWithinTheLimit() async throws {
        // Nobody listens on this port: the connection never becomes ready.
        let mac = CompanionSyncService(loopback: .init(
            isReceiver: true, deviceName: "Mac Q", kind: .mac, receiverID: "Q-1",
            senderEndpoint: .hostPort(host: "127.0.0.1", port: 9), trustStore: testStore()))
        cleanups.append { mac.stopLoopback() }
        XCTAssertEqual(mac.pair(withPhone: "loopback"), .started)
        try await waitUntil(CompanionSyncService.pairingStartSeconds + 3, "connecting ended") { mac.pairingStartPhoneID == nil }
        XCTAssertEqual(mac.pairingNotice, CompanionSyncService.pairingNoAnswerText(phoneName: "iPhone"))
        XCTAssertNil(mac.pairingPrompt)
        XCTAssertFalse(mac.isConnectedToPeer)
    }

    /// Loopback transfer time of one big file (the same test runs on Build 30 without encryption, to compare).
    func testS_LoopbackTransferTime() async throws {
        let a = try await addReceiver("Mac A", id: "A-1")
        let track = try song("Big", seconds: 600)                 // about 106 MB
        try await streamToAll([track])
        let deadline = Date().addingTimeInterval(60)
        while !a.service.isReceivingDirectStream && Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let began = Date()
        var most = 0.0
        while a.service.isReceivingDirectStream && most < 1 && Date() < deadline {
            most = max(most, a.service.directTransferProgress)
            try await Task.sleep(for: .milliseconds(5))
        }
        let seconds = Date().timeIntervalSince(began)
        try await waitUntil(30, "A plays Big") { self.isPlaying(a, "Big") }
        print("LOOPBACK transfer: \(track.fileSize) bytes in \(String(format: "%.2f", seconds)) s = \(String(format: "%.0f", Double(track.fileSize) / seconds / 1e6)) MB/s")
    }

}

// MARK: - Build 24

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("b24-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func libraryTrack(_ path: String, size: Int64 = 1000, title: String? = nil, artist: String? = "Artist",
                          album: String? = "Album", number: Int? = nil, seconds: Double = 200) -> Track {
    var track = Track(relativePath: path, fileSize: size, modified: Date(timeIntervalSince1970: 0), duration: seconds,
                      sampleRate: 44_100, channels: 2, formatName: "FLAC")
    track.title = title
    track.artist = artist
    track.album = album
    track.trackNumber = number
    return track
}

/// The queue, song and position come back after a restart, paused.
final class QueueMemoryTests: XCTestCase {
    private var folder: URL!
    private var covers: CoverStore!
    private var shuffle = false

    override func setUpWithError() throws {
        folder = try temporaryFolder()
        covers = CoverStore(directory: folder.appendingPathComponent("Covers"))
        shuffle = AppSettings.shared.shuffle
        AppSettings.shared.shuffle = false
    }

    override func tearDown() {
        AppSettings.shared.shuffle = shuffle
        try? FileManager.default.removeItem(at: folder)
    }

    private func library(_ names: [String]) -> LibraryStore {
        LibraryStore(tracks: names.map { libraryTrack("Album/\($0).flac", title: $0) }, covers: covers)
    }

    private func save(_ names: [String], index: Int, seconds: Double, order: [Int]? = nil) -> QueueStore {
        let store = QueueStore(directory: folder)
        let id = UUID()
        store.save(SavedQueue(id: id, paths: names.map { "Album/\($0).flac" }, unshuffledOrder: order,
                              place: .init(queueID: id, index: index, seconds: seconds)))
        store.flush()
        return store
    }

    private func titles(_ player: PlayerController) -> [String] { player.queue.map { $0.track.title ?? "" } }

    func testQueueSongAndPositionComeBackPaused() {
        let store = save(["a", "b", "c"], index: 1, seconds: 83.5)
        let player = PlayerController(settings: .shared)
        XCTAssertTrue(player.rememberQueue(in: store, library: library(["a", "b", "c"])))
        XCTAssertEqual(titles(player), ["a", "b", "c"])
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertEqual(player.position, 83.5)
        XCTAssertEqual(player.duration, 200)
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.isRestoredQueue)
    }

    func testAnEditedQueueIsSavedAndReadBack() {
        let store = save(["a", "b"], index: 0, seconds: 10)
        let songs = library(["a", "b", "c", "d"])
        let player = PlayerController(settings: .shared)
        player.rememberQueue(in: store, library: songs)
        player.addToQueue([songs.track(atRelativePath: "Album/c.flac")!])
        player.playNext([songs.track(atRelativePath: "Album/d.flac")!])
        player.saveQueueNow()
        store.flush()

        let next = PlayerController(settings: .shared)
        XCTAssertTrue(next.rememberQueue(in: QueueStore(directory: folder), library: songs))
        XCTAssertEqual(titles(next), ["a", "d", "b", "c"])
        XCTAssertEqual(next.currentIndex, 0)
        XCTAssertEqual(next.position, 10)
    }

    func testTurningShuffleOffAfterARestartGivesTheOldOrder() {
        AppSettings.shared.shuffle = true
        let store = save(["c", "a", "d", "b"], index: 0, seconds: 5, order: [1, 3, 0, 2])
        let player = PlayerController(settings: .shared)
        player.rememberQueue(in: store, library: library(["a", "b", "c", "d"]))
        player.toggleShuffle()
        XCTAssertEqual(titles(player), ["a", "b", "c", "d"])
        XCTAssertEqual(player.current?.track.title, "c", "the song stays the same")
    }

    func testMissingSongsAreLeftOut() {
        let store = save(["a", "b", "c", "d"], index: 2, seconds: 50)
        let player = PlayerController(settings: .shared)
        player.rememberQueue(in: store, library: library(["b", "c", "d"]))
        XCTAssertEqual(titles(player), ["b", "c", "d"])
        XCTAssertEqual(player.current?.track.title, "c")
        XCTAssertEqual(player.position, 50)

        let other = PlayerController(settings: .shared)
        other.rememberQueue(in: store, library: library(["a", "d"]))
        XCTAssertEqual(other.current?.track.title, "d", "the song itself is gone: the next one is ready")
        XCTAssertEqual(other.position, 0, "at its start")

        let none = PlayerController(settings: .shared)
        XCTAssertFalse(none.rememberQueue(in: store, library: library(["x"])))
        XCTAssertTrue(none.queue.isEmpty)
    }

    func testThePlaceOfAnotherQueueIsNotUsed() {
        let store = save(["a", "b"], index: 1, seconds: 20)
        store.save(SavedQueue.Place(queueID: UUID(), index: 0, seconds: 99))
        store.flush()
        XCTAssertEqual(store.load()?.place.index, 1)
        XCTAssertEqual(store.load()?.place.seconds, 20)
    }

    func testDamagedFilesAreIgnored() throws {
        let store = save(["a", "b"], index: 7, seconds: 20)
        XCTAssertNil(store.load(), "a place outside the list")
        try Data("not json".utf8).write(to: folder.appendingPathComponent("queue.json"))
        XCTAssertNil(store.load())
    }

    func testASongStreamedFromTheIPhoneIsNeverSaved() {
        let store = save(["a", "b"], index: 1, seconds: 20)
        let player = PlayerController(settings: .shared)
        player.rememberQueue(in: store, library: library(["a", "b"]))
        player.playDirectRemoteTrack(libraryTrack(Track.directStreamPrefix + "x.flac", title: "streamed"),
                                     streamID: UUID(), startAt: 30, paused: true)
        player.saveQueueNow()
        store.flush()
        XCTAssertEqual(store.load()?.paths, ["Album/a.flac", "Album/b.flac"], "this device's own queue stays")
        XCTAssertEqual(store.load()?.place.seconds, 20)
        player.stopDirectRemotePlayback()
        player.saveQueueNow()
        store.flush()
        XCTAssertEqual(store.load()?.paths.count, 2, "an empty queue doesn't replace it either")
        // The same song in an ordinary queue.
        let own = PlayerController(settings: .shared)
        own.rememberQueue(in: store, library: library(["a", "b"]))
        own.addToQueue([libraryTrack(Track.directStreamPrefix + "y.flac", title: "streamed")])
        own.saveQueueNow()
        store.flush()
        XCTAssertEqual(store.load()?.paths.count, 2)
    }

    func testARestoredQueueLeavesTheIPhoneInControl() {
        let store = save(["a"], index: 0, seconds: 5)
        let player = PlayerController(settings: .shared)
        XCTAssertFalse(player.showsOwnSong(remoteActive: false), "empty")
        player.rememberQueue(in: store, library: library(["a"]))
        XCTAssertTrue(player.showsOwnSong(remoteActive: false))
        XCTAssertFalse(player.showsOwnSong(remoteActive: true))
    }

    /// Plays for real: the place file is written about every 15 s, not with every tick of the timer (4 a second).
    func testPlayingWritesThePlaceRarely() async throws {
        let relative = "__queue_test__/\(UUID().uuidString.prefix(6)).wav"
        let url = LibraryStore.musicRoot.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
            ])
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100 * 40)!
            buffer.frameLength = buffer.frameCapacity
            try file.write(from: buffer)
        }
        let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let track = libraryTrack(relative, size: Int64(size), title: "real", seconds: 40)
        let player = PlayerController(settings: .shared)
        player.rememberQueue(in: QueueStore(directory: folder), library: LibraryStore(tracks: [track], covers: covers))
        player.play([track])
        defer { player.pause() }
        let place = folder.appendingPathComponent("queue-place.json")
        var dates = Set<Date>()
        for _ in 0..<180 {
            try await Task.sleep(for: .milliseconds(100))
            if let date = try? FileManager.default.attributesOfItem(atPath: place.path)[.modificationDate] as? Date { dates.insert(date) }
        }
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThan(player.position, 10)
        XCTAssertGreaterThanOrEqual(dates.count, 2, "saved again while playing")
        XCTAssertLessThanOrEqual(dates.count, 3)
        player.pause()
        player.saveQueueNow()
        let store = QueueStore(directory: folder)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(try XCTUnwrap(store.load()).place.seconds, player.position, accuracy: 0.5)
    }
}

/// One backup file, between devices whose paths differ.
final class BackupTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() {
        folders.forEach { try? FileManager.default.removeItem(at: $0) }
        folders = []
    }

    private func stores(device: String = "test-device") throws -> BackupStores {
        let root = try temporaryFolder()
        folders.append(root)
        return BackupStores(root: root, playlists: PlaylistStore(directory: root), favourites: FavouritesStore(directory: root),
                            stats: PlayStats(directory: root), covers: CoverStore(directory: root.appendingPathComponent("Covers")),
                            listening: ListeningTime(directory: root, deviceID: device))
    }

    private let phoneSongs = [
        libraryTrack("Album/01 One.flac", size: 111, title: "One", number: 1),
        libraryTrack("Album/02 Two.flac", size: 222, title: "Two", number: 2),
        libraryTrack("Loose.flac", size: 333, title: "ဝေလ", album: nil),
    ]
    private static let linked = "ext:7D3B6D1E-3C62-4C0B-9C53-0B8B1F6D0001/"
    private let macSongs = [
        libraryTrack(linked + "Artist/Album/01 One.flac", size: 111, title: "One", number: 1),
        // Renamed and tagged again on the Mac: another name and size, the same tags and length.
        libraryTrack(linked + "Artist/Album/Two (new).flac", size: 999, title: "Two", number: 2, seconds: 200.6),
        libraryTrack(linked + "Singles/Loose.flac", size: 333, title: "ဝေလ", album: nil),
    ]

    private func jpeg(_ shade: CGFloat) -> Data {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { context in
            UIColor(white: shade, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        return CoverStore.normalizedJPEG(from: image.pngData()!)!
    }

    private func write(_ text: String, _ folder: URL, _ path: String, _ ext: String, _ date: Date) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(OnlineLyrics.cacheKey(forPath: path) + "." + ext)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func read(_ folder: URL, _ path: String, _ ext: String) -> String? {
        try? String(contentsOf: folder.appendingPathComponent(OnlineLyrics.cacheKey(forPath: path) + "." + ext), encoding: .utf8)
    }

    private let day = Date(timeIntervalSince1970: 1_700_000_000)

    /// An iPhone with one of everything.
    private func phone() throws -> BackupStores {
        let s = try stores()
        s.playlists.merge([Playlist(id: UUID(), name: "Road", created: day, entries: phoneSongs.map(\.relativePath))])
        s.favourites.merge(["Loose.flac", "Album/01 One.flac"])
        s.stats.merge(["Album/02 Two.flac": .init(count: 7, last: day)])
        s.covers.store(jpeg: jpeg(0.2), for: phoneSongs[0])
        s.covers.store(jpeg: jpeg(0.8), for: phoneSongs[2])
        try write("[00:01.00] pasted", s.pastedFolder, "Album/01 One.flac", "lrc", day)
        try write("[00:01.00] picked", s.onlineFolder, "Album/02 Two.flac", "lrc", day)
        try write("", s.onlineFolder, "Album/02 Two.flac", "picked", day)
        try write("[00:01.00] found by the app", s.onlineFolder, "Album/01 One.flac", "lrc", day)
        try write("", s.onlineFolder, "Loose.flac", "off", day)
        return s
    }

    private func backup(_ s: BackupStores, _ tracks: [Track]) throws -> LibraryBackup {
        let made = LibraryBackup(from: .init(stores: s, tracks: tracks, eqProfiles: [], settings: ["shuffle": true]))
        return try LibraryBackup.decode(made.encoded())
    }

    func testIPhoneBackupFindsTheSameSongsOnTheMac() throws {
        let file = try backup(phone(), phoneSongs)
        XCTAssertEqual(file.lyricsCount, 2, "lyrics the app found by itself aren't in it")
        XCTAssertEqual(LibraryBackup.dictionary(file.settings)["shuffle"] as? Bool, true)

        let mac = try stores()
        let library = LibraryStore(tracks: macSongs, covers: mac.covers)
        let paths = macSongs.map(\.relativePath)
        let report = try file.restore(into: mac, library: library, settings: nil, includeSettings: false)
        XCTAssertEqual(report, .init(playlists: 1, favourites: 2, plays: 1, covers: 2, lyrics: 2, eqProfiles: 0, missingSongs: 0))
        XCTAssertEqual(mac.playlists.playlists.first?.entries, paths)
        XCTAssertEqual(mac.favourites.paths, [paths[2], paths[0]])
        XCTAssertEqual(mac.stats.entries[paths[1]]?.count, 7)
        XCTAssertTrue(mac.covers.hasOwnCover(for: macSongs[0]))
        XCTAssertTrue(mac.covers.hasOwnCover(for: macSongs[2]), "a cover of one song follows it to its new path")
        XCTAssertNotNil(library.tracks.first { $0.relativePath == paths[2] }?.artworkKey, "shown at once")
        XCTAssertEqual(read(mac.pastedFolder, paths[0], "lrc"), "[00:01.00] pasted")
        XCTAssertEqual(read(mac.onlineFolder, paths[1], "lrc"), "[00:01.00] picked")
        XCTAssertNotNil(read(mac.onlineFolder, paths[1], "picked"))
        XCTAssertNotNil(read(mac.onlineFolder, paths[2], "off"))

        let again = try file.restore(into: mac, library: library, settings: nil, includeSettings: false)
        XCTAssertTrue(again.isEmpty, "the same file twice adds nothing: \(again)")
        // And back on the iPhone it came from.
        let phoneAgain = try phone()
        let own = try backup(phoneAgain, phoneSongs)
            .restore(into: phoneAgain, library: LibraryStore(tracks: phoneSongs, covers: phoneAgain.covers), settings: nil, includeSettings: false)
        XCTAssertTrue(own.isEmpty, "\(own)")
    }

    func testRestoringKeepsWhatIsNewerHere() throws {
        let file = try backup(phone(), phoneSongs)
        let s = try stores()
        let library = LibraryStore(tracks: phoneSongs, covers: s.covers)
        let mine = Playlist(id: UUID(), name: "Road", created: day, entries: ["Loose.flac"])
        s.playlists.merge([mine])
        s.stats.merge(["Album/02 Two.flac": .init(count: 9, last: day.addingTimeInterval(-100))])
        s.covers.store(jpeg: jpeg(0.5), for: phoneSongs[0])
        try write("mine, newer", s.pastedFolder, "Album/01 One.flac", "lrc", day.addingTimeInterval(60))
        try write("mine, older", s.onlineFolder, "Album/02 Two.flac", "lrc", day.addingTimeInterval(-60))
        try write("", s.onlineFolder, "Album/02 Two.flac", "picked", day)
        // The backup's pictures were made a moment ago; make this one clearly newer.
        let hash = try XCTUnwrap(s.covers.savedMap().values.first)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)],
                                              ofItemAtPath: s.covers.fileURL(hash: hash).path)
        _ = try file.restore(into: s, library: library, settings: nil, includeSettings: false)
        XCTAssertEqual(s.playlists.playlists.first, mine, "a playlist here is never changed")
        XCTAssertEqual(s.playlists.playlists.map(\.name), ["Road", "Road (backup)"])
        XCTAssertEqual(s.stats.entries["Album/02 Two.flac"], .init(count: 9, last: day))
        XCTAssertEqual(s.covers.artworkKey(for: phoneSongs[0]), CoverStore.keyPrefix + hash)
        XCTAssertEqual(read(s.pastedFolder, "Album/01 One.flac", "lrc"), "mine, newer")
        XCTAssertEqual(read(s.onlineFolder, "Album/02 Two.flac", "lrc"), "[00:01.00] picked")
    }

    func testUndoPutsEverythingBack() throws {
        let file = try backup(phone(), phoneSongs)
        let s = try stores()
        let library = LibraryStore(tracks: phoneSongs, covers: s.covers)
        s.playlists.merge([Playlist(id: UUID(), name: "Mine", created: day, entries: ["Loose.flac"])])
        s.favourites.merge(["Album/02 Two.flac"])
        s.covers.store(jpeg: jpeg(0.5), for: phoneSongs[0])
        try FileManager.default.setAttributes([.modificationDate: day.addingTimeInterval(-9999)],
                                              ofItemAtPath: s.covers.fileURL(hash: s.covers.savedMap().values.first!).path)
        try write("mine", s.pastedFolder, "Album/01 One.flac", "lrc", day.addingTimeInterval(-60))
        func state() -> [String: Data] {
            s.playlists.flush(); s.favourites.flush(); s.stats.flush()
            var files: [String: Data] = [:]
            for case let url as URL in FileManager.default.enumerator(at: s.root, includingPropertiesForKeys: nil)! where !url.hasDirectoryPath {
                files[url.path.components(separatedBy: s.root.lastPathComponent + "/").last!] = try? Data(contentsOf: url)
            }
            return files
        }
        let before = state()
        XCTAssertNil(RestoreUndo.date(s))
        _ = try file.restore(into: s, library: library, settings: nil, includeSettings: false)
        XCTAssertNotNil(RestoreUndo.date(s))
        XCTAssertNotEqual(state(), before)
        XCTAssertEqual(s.playlists.playlists.count, 2)
        XCTAssertTrue(RestoreUndo.undo(stores: s, library: library, settings: nil))
        XCTAssertEqual(state(), before, "byte for byte")
        XCTAssertEqual(s.playlists.playlists.map(\.name), ["Mine"])
        XCTAssertEqual(s.favourites.paths, ["Album/02 Two.flac"])
        XCTAssertTrue(s.stats.entries.isEmpty)
        XCTAssertFalse(RestoreUndo.undo(stores: s, library: library, settings: nil), "only once")
    }

    func testNothingIsRestoredWithoutASafetyCopy() throws {
        let file = try backup(phone(), phoneSongs)
        var s = try stores()
        // A file where the folder should be: nothing can be written there.
        let blocked = s.root.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        s.root = blocked
        XCTAssertThrowsError(try file.restore(into: s, library: LibraryStore(tracks: phoneSongs, covers: s.covers),
                                              settings: nil, includeSettings: false))
        XCTAssertTrue(s.playlists.playlists.isEmpty)
        XCTAssertTrue(s.favourites.paths.isEmpty)
    }

    func testMissingSongsKeepTheirPlaceAndComeLater() throws {
        let file = try backup(phone(), phoneSongs)
        let mac = try stores()
        let first = LibraryStore(tracks: [macSongs[0]], covers: mac.covers)
        let report = try file.restore(into: mac, library: first, settings: nil, includeSettings: false)
        XCTAssertEqual(report.missingSongs, 2)
        XCTAssertEqual(mac.playlists.playlists.first?.entries.count, 3, "no entry is lost")
        _ = try file.restore(into: mac, library: LibraryStore(tracks: macSongs, covers: mac.covers), settings: nil, includeSettings: false)
        XCTAssertEqual(mac.playlists.playlists.count, 1, "not added twice")
        XCTAssertEqual(mac.favourites.paths.count, 2)
        XCTAssertEqual(read(mac.onlineFolder, macSongs[1].relativePath, "lrc"), "[00:01.00] picked")
    }

    func testAnotherSongAtTheSamePathIsNotMistaken() throws {
        let library = LibraryStore(tracks: [libraryTrack("Album/01.flac", size: 5, title: "Other", artist: "X"),
                                            libraryTrack("B/01.flac", size: 111, title: "One")], covers: try stores().covers)
        let song = LibraryBackup.Song(libraryTrack("Album/01.flac", size: 111, title: "One"))
        XCTAssertEqual(SongMatcher(library: library).track(for: "Album/01.flac", song: song)?.relativePath, "B/01.flac")
        let gone = LibraryBackup.Song(libraryTrack("Album/01.flac", size: 42, title: "Third"))
        XCTAssertNil(SongMatcher(library: library).track(for: "Album/01.flac", song: gone))
        // Two versions with the same tags and length: no guess.
        let twins = LibraryStore(tracks: [libraryTrack("x/1.flac", size: 1, title: "One"), libraryTrack("y/2.flac", size: 2, title: "One")],
                                 covers: try stores().covers)
        XCTAssertNil(SongMatcher(library: twins).track(for: "Album/01.flac", song: song))
    }

    func testBadFilesAreRefusedAndBadEntriesDropped() throws {
        XCTAssertThrowsError(try LibraryBackup.decode(Data("hello".utf8)))
        XCTAssertThrowsError(try LibraryBackup.decode(Data()))
        var file = try backup(phone(), phoneSongs)
        file.version = 2
        XCTAssertThrowsError(try LibraryBackup.decode(file.encoded())) { XCTAssertEqual($0 as? LibraryBackup.Problem, .tooNew) }
        file.version = 1
        let good = file.pictures.first!
        file.pictures["../../evil"] = good.value
        file.pictures[String(repeating: "a", count: 64)] = good.value            // the wrong hash
        file.covers["album:x"] = "../../evil"
        file.covers["album:y"] = String(repeating: "a", count: 64)
        file.pasted["../../evil"] = .init(path: nil, text: "x", date: day)
        file.favourites += ["../../etc/passwd", "/etc/passwd", Track.directStreamPrefix + "x"]
        file.playlists[0].entries.append("Album/../../x")
        let clean = try LibraryBackup.decode(file.encoded())
        XCTAssertEqual(clean.pictures.count, 2)
        XCTAssertEqual(clean.covers.count, 2)
        XCTAssertEqual(clean.pasted.count, 1)
        XCTAssertEqual(clean.favourites.count, 2)
        XCTAssertEqual(clean.playlists[0].entries.count, 3)
        // Cut off in the middle, as after a broken download.
        let data = try file.encoded()
        XCTAssertThrowsError(try LibraryBackup.decode(data.prefix(data.count / 2)))
    }

    func testSettingsComeBackAndNonsenseIsIgnored() throws {
        let settings = AppSettings.shared
        let before = settings.backupValues()
        defer { settings.apply(backup: before) }
        settings.replayGainPreampDB = -3.5
        settings.eqBands = EQPreset.frequencies.indices.map { Float($0) / 2 }
        settings.dsdMode = .dop
        settings.upsampleMaxRate = 192_000
        let data = try PropertyListSerialization.data(fromPropertyList: settings.backupValues(), format: .binary, options: 0)
        settings.replayGainPreampDB = 0
        settings.eqBands = EQPreset.frequencies.map { _ in 0 }
        settings.dsdMode = .pcm
        settings.upsampleMaxRate = 96_000
        settings.apply(backup: LibraryBackup.dictionary(data))
        XCTAssertEqual(settings.replayGainPreampDB, -3.5)
        XCTAssertEqual(settings.eqBands, EQPreset.frequencies.indices.map { Float($0) / 2 })
        XCTAssertEqual(settings.dsdMode, .dop)
        XCTAssertEqual(settings.upsampleMaxRate, 192_000)
        settings.apply(backup: ["rgPreamp": 90.0, "dsdMode": "loud", "eqBands": [1.0], "upsampleMax": 0.0, "shuffle": "yes"])
        XCTAssertEqual(settings.replayGainPreampDB, -3.5)
        XCTAssertEqual(settings.dsdMode, .dop)
        XCTAssertEqual(settings.eqBands.count, EQPreset.frequencies.count)
        XCTAssertEqual(settings.upsampleMaxRate, 192_000)
    }

    func testWritingAndReadingTheFile() throws {
        let made = LibraryBackup(from: .init(stores: try phone(), tracks: phoneSongs, eqProfiles: [], settings: [:]))
        let url = try made.write()
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(LibraryBackup.isBackup(url))
        let back = try LibraryBackup.read(url)
        XCTAssertEqual(back.playlists, made.playlists)
        XCTAssertEqual(back.songs, made.songs)
        XCTAssertEqual(back.covers, made.covers)
        XCTAssertEqual(UTType(filenameExtension: LibraryBackup.fileExtension)?.identifier, "app.hiresplayer.backup",
                       "Files and AirDrop know the type")
    }
}


// MARK: - Build 25

/// Listening time: only heard time, per device and day, in its own file, through backups and Undo.
final class ListeningTimeTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() {
        folders.forEach { try? FileManager.default.removeItem(at: $0) }
        folders = []
    }

    private func folder() throws -> URL {
        let url = try temporaryFolder()
        folders.append(url)
        return url
    }

    func testOnlyHeardTimeCounts() {
        var meter = ListeningMeter()
        let song = UUID()
        XCTAssertEqual(meter.read(entry: song, at: 0, duration: 10, playing: true).seconds, 0, "the first reading only starts")
        XCTAssertEqual(meter.read(entry: song, at: 0.25, duration: 10, playing: true).seconds, 0.25)
        XCTAssertEqual(meter.read(entry: song, at: 0.5, duration: 10, playing: false).seconds, 0, "paused")
        XCTAssertEqual(meter.read(entry: song, at: 0.5, duration: 10, playing: true).seconds, 0, "waiting for data: no step")
        XCTAssertEqual(meter.read(entry: song, at: 7, duration: 10, playing: true).seconds, 0, "a seek ahead")
        XCTAssertEqual(meter.read(entry: song, at: 2, duration: 10, playing: true).seconds, 0, "a seek back")
        var total = 0.0
        var plays = 0
        for i in 1...16 {
            let r = meter.read(entry: song, at: 2 + Double(i) * 0.25, duration: 10, playing: true)
            total += r.seconds
            plays += r.play ? 1 : 0
        }
        XCTAssertEqual(total, 4, accuracy: 0.001)
        XCTAssertEqual(plays, 0, "not half of the song yet")
        let r = meter.read(entry: song, at: 7, duration: 10, playing: true)
        XCTAssertTrue(r.play, "half of the song heard (0.25 + 4 + 1)")
        XCTAssertFalse(meter.read(entry: song, at: 8, duration: 10, playing: true).play, "a play counts once")
        let next = meter.read(entry: UUID(), at: 0, duration: 10, playing: true)
        XCTAssertTrue(next.changedSong)
        XCTAssertEqual(next.seconds, 0)
    }

    func testBucketsByDeviceDayAndSongInTheirOwnFile() throws {
        let dir = try folder()
        let stats = PlayStats(directory: dir)
        stats.recordPlay(of: "Album/01.flac")
        stats.flush()
        let statsBefore = try Data(contentsOf: dir.appendingPathComponent("play-stats.json"))

        let time = ListeningTime(directory: dir, deviceID: "phone")
        let day1 = Date(timeIntervalSince1970: 1_766_570_000)
        let day2 = day1.addingTimeInterval(86_400)
        time.add(seconds: 30, song: "Album/01.flac", at: day1)
        time.add(seconds: 15, plays: 1, song: "Album/01.flac", at: day1)
        time.add(seconds: 5, song: "Album/01.flac", at: day2)
        time.add(seconds: 9, song: Track.directStreamPrefix + "x.flac", at: day1)
        time.add(seconds: .nan, song: "Album/02.flac", at: day1)
        let key1 = ListeningTime.dayKey(day1), key2 = ListeningTime.dayKey(day2)
        XCTAssertNotEqual(key1, key2)
        XCTAssertEqual(time.days["phone"]?[key1]?["Album/01.flac"], .init(seconds: 45, plays: 1))
        XCTAssertEqual(time.days["phone"]?[key2]?["Album/01.flac"], .init(seconds: 5, plays: 0))
        XCTAssertEqual(time.songPaths, ["Album/01.flac"], "a streamed song and nonsense are never kept")

        let file = dir.appendingPathComponent("listening-time.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "not written with every tick")
        time.saveNow()
        time.flush()
        XCTAssertEqual(ListeningTime(directory: dir, deviceID: "phone").days, time.days)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("play-stats.json")), statsBefore,
                       "Build 24 still reads its file as it was")
        XCTAssertEqual(PlayStats(directory: dir).count(for: "Album/01.flac"), 1)

        time.clear()
        time.flush()
        XCTAssertTrue(ListeningTime(directory: dir, deviceID: "phone").days.isEmpty, "Clear History clears it")
    }

    func testDayKeyIsTheLocalDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        // 2026-12-24 20:00 UTC is already the 25th in Tokyo.
        let date = Date(timeIntervalSince1970: 1_798_142_400)
        XCTAssertEqual(ListeningTime.dayKey(date, calendar: calendar), "2026-12-25")
        calendar.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(ListeningTime.dayKey(date, calendar: calendar), "2026-12-24")
    }

    private func stores(_ device: String) throws -> BackupStores {
        let root = try folder()
        return BackupStores(root: root, playlists: PlaylistStore(directory: root), favourites: FavouritesStore(directory: root),
                            stats: PlayStats(directory: root), covers: CoverStore(directory: root.appendingPathComponent("Covers")),
                            listening: ListeningTime(directory: root, deviceID: device))
    }

    private let phoneSongs = [libraryTrack("Album/01 One.flac", size: 111, title: "One", number: 1)]
    private let macSongs = [libraryTrack("ext:7D3B6D1E-3C62-4C0B-9C53-0B8B1F6D0001/Artist/Album/01 One.flac",
                                         size: 111, title: "One", number: 1)]

    func testBackupMergesTheLargerValueAndUndoPutsItBack() throws {
        let phone = try stores("phone")
        phone.listening.add(seconds: 120, plays: 1, song: "Album/01 One.flac", at: Date(timeIntervalSince1970: 1_766_570_000))
        let made = LibraryBackup(from: .init(stores: phone, tracks: phoneSongs, eqProfiles: [], settings: [:]))
        let file = try LibraryBackup.decode(made.encoded())
        XCTAssertNotNil(file.songs["Album/01 One.flac"], "a song with only listening time is described too")

        let mac = try stores("mac")
        let day = ListeningTime.dayKey(Date(timeIntervalSince1970: 1_766_570_000))
        mac.listening.add(seconds: 50, song: macSongs[0].relativePath)
        mac.listening.saveNow()
        mac.listening.flush()
        let before = try Data(contentsOf: mac.root.appendingPathComponent("listening-time.json"))
        let library = LibraryStore(tracks: macSongs, covers: mac.covers)

        let report = try file.restore(into: mac, library: library, settings: nil, includeSettings: false)
        XCTAssertEqual(report.listening, 1)
        XCTAssertEqual(mac.listening.days["phone"]?[day]?[macSongs[0].relativePath], .init(seconds: 120, plays: 1),
                       "the phone's time comes under the Mac's path for the song")
        XCTAssertEqual(mac.listening.days["mac"]?.values.first?[macSongs[0].relativePath]?.seconds, 50, "the Mac's own stays")

        XCTAssertTrue(RestoreUndo.undo(stores: mac, library: library, settings: nil))
        mac.listening.flush()
        XCTAssertNil(mac.listening.days["phone"], "Undo takes the backup's time away again")
        XCTAssertEqual(try Data(contentsOf: mac.root.appendingPathComponent("listening-time.json")), before)

        XCTAssertEqual(try file.restore(into: mac, library: library, settings: nil, includeSettings: false).listening, 1)
        let again = try file.restore(into: mac, library: library, settings: nil, includeSettings: false)
        XCTAssertTrue(again.isEmpty, "restoring twice adds nothing: \(again)")
        // Larger here: stays.
        var smaller = file
        smaller.listening?["phone"]?[day]?["Album/01 One.flac"] = .init(seconds: 10, plays: 0)
        XCTAssertEqual(try smaller.restore(into: mac, library: library, settings: nil, includeSettings: false).listening, 0)
        XCTAssertEqual(mac.listening.days["phone"]?[day]?[macSongs[0].relativePath], .init(seconds: 120, plays: 1))
    }

    func testOldBackupsStillOpenAndBadEntriesAreDropped() throws {
        let phone = try stores("phone")
        var made = LibraryBackup(from: .init(stores: phone, tracks: phoneSongs, eqProfiles: [], settings: [:]))
        XCTAssertNil(made.listening, "nothing to keep: the file looks like a Build 24 one")
        let old = try LibraryBackup.decode(made.encoded())
        XCTAssertNil(old.listening)
        let mac = try stores("mac")
        XCTAssertNoThrow(try old.restore(into: mac, library: LibraryStore(tracks: macSongs, covers: mac.covers),
                                         settings: nil, includeSettings: false))

        made.listening = ["phone": ["2026-12-24": ["Album/01 One.flac": .init(seconds: 5, plays: 1),
                                                   "../../evil": .init(seconds: 5, plays: 1),
                                                   "Album/x.flac": .init(seconds: -3, plays: 0)],
                                    "yesterday": ["Album/01 One.flac": .init(seconds: 5, plays: 1)]]]
        let clean = try LibraryBackup.decode(made.encoded())
        XCTAssertEqual(clean.listening, ["phone": ["2026-12-24": ["Album/01 One.flac": .init(seconds: 5, plays: 1)]]])
    }

    /// Plays for real: heard time is counted for this device's own song, and a song streamed here never is.
    func testPlayerCountsItsOwnSongsOnly() async throws {
        let dir = try folder()
        let relative = "__listen_test__/\(UUID().uuidString.prefix(6)).wav"
        let url = LibraryStore.musicRoot.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
            ])
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100 * 20)!
            buffer.frameLength = buffer.frameCapacity
            try file.write(from: buffer)
        }
        let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let track = libraryTrack(relative, size: Int64(size), title: "real", seconds: 20)
        let time = ListeningTime(directory: dir, deviceID: "here")
        let player = PlayerController(settings: .shared)
        player.listening = time
        player.play([track])
        try await Task.sleep(for: .seconds(3))
        player.pause()
        let heard = time.days["here"]?.values.first?[relative]?.seconds ?? 0
        XCTAssertGreaterThan(heard, 1.5)
        XCTAssertLessThan(heard, 3.5)
        time.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("listening-time.json").path),
                      "a pause saves at once")
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(time.days["here"]?.values.first?[relative]?.seconds ?? 0, heard, accuracy: 0.01, "paused: nothing more")

        // The same file, played as a song streamed from another device.
        let receiver = PlayerController(settings: .shared)
        // A device of its own: its own folder, so it doesn't read the first player's file.
        let receiverDir = try folder()
        let other = ListeningTime(directory: receiverDir, deviceID: "receiver")
        receiver.listening = other
        receiver.playDirectRemoteTrack(track, streamID: UUID(), startAt: 0, paused: false)
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(receiver.isPlaying)
        XCTAssertGreaterThan(receiver.position, 0.5, "it really plays")
        receiver.stopDirectRemotePlayback()
        other.flush()
        XCTAssertTrue(other.days.isEmpty, "a receiver never saves a song streamed to it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiverDir.appendingPathComponent("listening-time.json").path))
    }
}

/// Siri, Shortcuts and Spotlight: clear answers when there is nothing to play, and only what changed is indexed.
@MainActor
final class SiriAndSpotlightTests: XCTestCase {
    private let songs = [
        libraryTrack("Album/01 One.flac", title: "One", number: 1),
        libraryTrack("Album/02 Two.flac", title: "Two", number: 2),
    ]

    private func library(_ tracks: [Track]) throws -> LibraryStore {
        LibraryStore(tracks: tracks, covers: CoverStore(directory: try temporaryFolder()))
    }

    func testNothingToPlayIsSaidPlainly() throws {
        let player = PlayerController(settings: .shared)
        let empty = try library([])
        XCTAssertEqual(QuickPlay.playFavourites(player: player, library: empty, favourites: ["Album/01 One.flac"]),
                       .nothing("There are no songs in your Favourites yet."))
        XCTAssertEqual(QuickPlay.shuffleAll(player: player, library: empty), .nothing("There is no music in Apex Hi-Res Player yet."))
        XCTAssertEqual(QuickPlay.playPause(player: player).text, "Nothing is playing. Ask to play your Favourites or a playlist.")
        XCTAssertEqual(QuickPlay.next(player: player), .nothing("Nothing is playing."))
        XCTAssertEqual(QuickPlay.play(nil, player: player, library: empty), .nothing("That playlist isn't on this device."))
        let away = Playlist(id: UUID(), name: "Road", created: Date(), entries: ["Elsewhere/x.flac"])
        XCTAssertEqual(QuickPlay.play(away, player: player, library: try library(songs)),
                       .nothing("\u{201C}Road\u{201D} has no songs on this device."))
        XCTAssertNil(player.current, "nothing was started")
        XCTAssertFalse(player.isPlaying)
    }

    func testFavouritesAreFoundInTheLibrary() throws {
        let found = QuickPlay.favourites(library: try library(songs), favourites: ["Album/02 Two.flac", "Gone/x.flac"])
        XCTAssertEqual(found.map(\.title), ["Two"])
    }

    func testSpotlightResultsLeadToTheSongOrAlbum() throws {
        let lib = try library(songs)
        let album = try XCTUnwrap(lib.albums.first)
        XCTAssertEqual(QuickPlay.found("song:Album/02 Two.flac", library: lib), .song(album, index: 1))
        XCTAssertEqual(QuickPlay.found("album:" + album.id, library: lib), .album(album))
        XCTAssertNil(QuickPlay.found("song:Gone.flac", library: lib), "a deleted song opens nothing")
        XCTAssertNil(QuickPlay.found("nonsense", library: lib))
    }

    func testOnlyWhatChangedIsSentAndGoneSongsAreRemoved() throws {
        let lib = try library(songs + [libraryTrack(Track.directStreamPrefix + "streamed.flac", title: "Streamed")])
        let items = SpotlightIndex.items(tracks: lib.tracks, albums: lib.albums)
        XCTAssertFalse(items.contains { $0.id.contains(Track.directStreamPrefix) }, "a streamed song is never indexed")
        XCTAssertEqual(items.filter { !$0.isAlbum }.count, 2)
        XCTAssertEqual(items.filter(\.isAlbum).count, 1)

        let first = SpotlightIndex.plan(items, indexed: [:])
        XCTAssertEqual(first.send.count, items.count)
        XCTAssertTrue(first.remove.isEmpty)
        var indexed = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.signature) })
        XCTAssertTrue(SpotlightIndex.plan(items, indexed: indexed).send.isEmpty, "unchanged: nothing is sent again")

        indexed["song:Deleted.flac"] = "x"
        var renamed = items
        renamed[0].title = "One (Remastered)"
        let next = SpotlightIndex.plan(renamed, indexed: indexed)
        XCTAssertEqual(next.send.map(\.id), [renamed[0].id])
        XCTAssertEqual(next.remove, ["song:Deleted.flac"])
    }

    func testTheSettingCanBeFound() {
        XCTAssertTrue(SettingsSearch.matches(id: SettingsSearch.ID.spotlight, query: "spotlight"))
        XCTAssertTrue(SettingsSearch.matches(id: SettingsSearch.ID.spotlight, query: "siri"))
        XCTAssertTrue(AppSettings.shared.showInSpotlight || UserDefaults.standard.object(forKey: "showInSpotlight") != nil,
                      "on unless turned off")
    }
}

/// Cover Flow: only an iPhone turned sideways; the middle cover faces you, Reduce Motion is flat.
final class CoverFlowTests: XCTestCase {
    func testOnlyOnASidewaysIPhone() {
        XCTAssertTrue(CoverFlow.isOn(idiom: .phone, heightClass: .compact))
        XCTAssertFalse(CoverFlow.isOn(idiom: .phone, heightClass: .regular), "upright")
        XCTAssertFalse(CoverFlow.isOn(idiom: .pad, heightClass: .compact), "never on iPad")
        XCTAssertFalse(CoverFlow.isOn(idiom: .mac, heightClass: .compact))
    }

    func testTheMiddleCoverFacesYouAndTheOthersTurnAway() {
        let middle = CoverFlow.tilt(offset: 0, reduceMotion: false)
        XCTAssertEqual(middle.degrees, 0)
        XCTAssertEqual(middle.scale, 1)
        let right = CoverFlow.tilt(offset: 3, reduceMotion: false)
        let left = CoverFlow.tilt(offset: -3, reduceMotion: false)
        XCTAssertEqual(right.degrees, -55, "far covers turn no further")
        XCTAssertEqual(left.degrees, 55)
        XCTAssertLessThan(right.scale, 1)
        XCTAssertGreaterThan(right.shift, 0, "covers beside the middle one move outwards, so it stays clear")
        XCTAssertLessThan(left.shift, 0)
        XCTAssertEqual(CoverFlow.tilt(offset: .nan, reduceMotion: false).degrees, 0)
    }

    func testReduceMotionIsAFlatRow() {
        for offset in [-2.0, -0.5, 0, 0.5, 2] as [CGFloat] {
            let t = CoverFlow.tilt(offset: offset, reduceMotion: true)
            XCTAssertEqual(t.degrees, 0)
            XCTAssertEqual(t.shift, 0)
        }
    }
}

// MARK: - Build 31: Hi-Res Connect pairing and encryption

/// Two secure channels joined in memory. Frames wait in a queue per direction until `pump` hands them over,
/// so a test can change, repeat, drop or reorder them on the way.
fileprivate final class SecureWire: @unchecked Sendable {
    enum Way { case toResponder, toInitiator }
    private let lock = NSLock()
    private var queues: [Way: [Data]] = [.toResponder: [], .toInitiator: []]
    /// Every frame that went past, by direction, as sent.
    private(set) var sent: [Way: [Data]] = [.toResponder: [], .toInitiator: []]

    func push(_ frame: Data, _ way: Way) {
        lock.withLock {
            queues[way]!.append(frame)
            sent[way]!.append(frame)
        }
    }

    func take(_ way: Way) -> [Data] {
        lock.withLock {
            let frames = queues[way]!
            queues[way] = []
            return frames
        }
    }

    func sentFrames(_ way: Way) -> [Data] { lock.withLock { sent[way]! } }
}

/// Counts completion calls from any thread.
fileprivate final class LockedCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Error?] = []
    func add(_ error: Error?) { lock.withLock { list.append(error) } }
    var count: Int { lock.withLock { list.count } }
    var errors: [Error?] { lock.withLock { list } }
}

/// Build 32: the identity and paired-device files are owner-only.
final class Build32KeyFileTests: XCTestCase {
    private func permissions(_ url: URL) throws -> Int16 {
        let value = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        return try XCTUnwrap(value).int16Value & 0o777
    }

    func testNewKeyAndPairedDevicesAreOwnerOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hrc-perm-\(UUID().uuidString)", isDirectory: true)
        let store = CompanionTrustStore(directory: folder)
        defer { store.eraseForTests() }
        _ = try store.identityKey()
        store.trust(CompanionTrustedDevice(publicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                                           name: "My iPhone", kind: .iphone, receiverID: nil, pairedAt: Date()))
        XCTAssertEqual(try permissions(folder), 0o700)
        XCTAssertEqual(try permissions(folder.appendingPathComponent("identity.key")), 0o600)
        XCTAssertEqual(try permissions(folder.appendingPathComponent("trusted-devices.json")), 0o600)
    }

    /// A Build 31 key file (default permissions) is kept as it is, only made owner-only.
    func testExistingKeyIsKeptAndMadeOwnerOnly() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("hrc-perm-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        let old = Curve25519.Signing.PrivateKey()
        let keyFile = folder.appendingPathComponent("identity.key")
        try old.rawRepresentation.write(to: keyFile)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: keyFile.path)
        let store = CompanionTrustStore(directory: folder)
        defer { store.eraseForTests() }
        XCTAssertEqual(try store.identityKey().rawRepresentation, old.rawRepresentation, "the same key, never a new one")
        XCTAssertEqual(try permissions(folder), 0o700)
        XCTAssertEqual(try permissions(keyFile), 0o600)
        XCTAssertEqual(try Data(contentsOf: keyFile), old.rawRepresentation)
    }
}

final class Build31SecureChannelTests: XCTestCase {
    typealias Channel = CompanionSecureChannel

    fileprivate struct Ends {
        let initiator: Channel
        let responder: Channel
        let wire: SecureWire
        var iItems: [Channel.Item] = []
        var rItems: [Channel.Item] = []

        var iEvents: [Channel.Event] { iItems.compactMap { if case .event(let e) = $0 { return e }; return nil } }
        var rEvents: [Channel.Event] { rItems.compactMap { if case .event(let e) = $0 { return e }; return nil } }
        var rFrames: [CompanionWireFrame] { rItems.compactMap { if case .frame(let f) = $0 { return f }; return nil } }
        var iFrames: [CompanionWireFrame] { iItems.compactMap { if case .frame(let f) = $0 { return f }; return nil } }

        /// Hands every waiting frame over, both ways, until nothing is left. `change` may alter a frame on its way.
        mutating func pump(change: ((Data, SecureWire.Way) -> Data)? = nil) {
            var moved = true
            while moved {
                moved = false
                for frame in wire.take(.toResponder) {
                    moved = true
                    let f = change?(frame, .toResponder) ?? frame
                    rItems += responder.ingest(f)
                }
                for frame in wire.take(.toInitiator) {
                    moved = true
                    let f = change?(frame, .toInitiator) ?? frame
                    iItems += initiator.ingest(f)
                }
            }
        }
    }

    private func ends(mode: Channel.Mode = .reconnect,
                      receiverKey: Curve25519.Signing.PrivateKey = .init(),
                      phoneKey: Curve25519.Signing.PrivateKey = .init(),
                      receiverTrusts: Bool = true, phoneTrusts: Bool = true,
                      expectedPhoneKey: Data? = nil) -> Ends {
        let wire = SecureWire()
        let i = Channel(role: .initiator, mode: mode, identity: receiverKey, name: "Test Mac", kind: .mac,
                        receiverID: "R-1", expectedPeerKey: expectedPhoneKey, isTrusted: { _ in receiverTrusts },
                        transport: { frame, done in wire.push(frame, .toResponder); done(nil) })
        let r = Channel(role: .responder, identity: phoneKey, name: "Test iPhone", kind: .iphone, receiverID: nil,
                        isTrusted: { _ in phoneTrusts },
                        transport: { frame, done in wire.push(frame, .toInitiator); done(nil) })
        return Ends(initiator: i, responder: r, wire: wire)
    }

    private func isClosed(_ events: [Channel.Event]) -> Bool {
        events.contains { if case .closed = $0 { return true }; return false }
    }

    private func body(_ message: CompanionWireMessage) -> Data { try! CompanionWireMessage.encodeBody(message) }

    /// Runs a trusted reconnect to the end.
    private func established() -> Ends {
        var e = ends()
        e.initiator.start()
        e.pump()
        e.responder.sendVerdict(.accepted)
        e.pump()
        XCTAssertTrue(e.initiator.isEstablished && e.responder.isEstablished, "set up: trusted link")
        return e
    }

    // Both people see the same code, and the link is trusted only when both confirmed.
    func testPairingShowsTheSameCodeOnBothAndNeedsBothConfirmations() {
        let receiverKey = Curve25519.Signing.PrivateKey(), phoneKey = Curve25519.Signing.PrivateKey()
        var e = ends(mode: .pair, receiverKey: receiverKey, phoneKey: phoneKey, receiverTrusts: false, phoneTrusts: false)
        e.initiator.start()
        e.pump()
        guard case .peerIdentified(let receiver, let mode)? = e.rEvents.last else { return XCTFail("\(e.rEvents)") }
        XCTAssertEqual(mode, .pair)
        XCTAssertEqual(receiver.publicKey, receiverKey.publicKey.rawRepresentation)
        XCTAssertEqual(receiver.name, "Test Mac")
        XCTAssertEqual(receiver.receiverID, "R-1")
        let phoneCode = e.responder.sendVerdict(.pairing)
        e.pump()
        guard case .pairingCode(let receiverCode, let phone)? = e.iEvents.last else { return XCTFail("\(e.iEvents)") }
        XCTAssertEqual(phoneCode, receiverCode, "same 6 digits on both screens")
        XCTAssertEqual(receiverCode.count, 6)
        XCTAssertTrue(receiverCode.allSatisfy(\.isNumber))
        XCTAssertEqual(phone.publicKey, phoneKey.publicKey.rawRepresentation)

        // No app message either way until both confirmed.
        XCTAssertFalse(e.initiator.sendApp(body(.hello(deviceName: "x"))))
        XCTAssertFalse(e.responder.sendApp(body(.hello(deviceName: "x"))))

        XCTAssertNil(e.initiator.confirmPairing(), "the other person has not confirmed yet")
        XCTAssertFalse(e.initiator.isEstablished)
        e.pump()
        XCTAssertEqual(e.rEvents.last, .peerConfirmedPairing)
        XCTAssertFalse(e.responder.isEstablished, "one confirmation is not enough")
        XCTAssertEqual(e.responder.confirmPairing()?.publicKey, receiverKey.publicKey.rawRepresentation)
        e.pump()
        XCTAssertEqual(e.iEvents.last, .established(phone, newlyPaired: true))
        XCTAssertTrue(e.initiator.isEstablished && e.responder.isEstablished)

        XCTAssertTrue(e.initiator.sendApp(body(.hello(deviceName: "Mac"))))
        XCTAssertTrue(e.responder.sendApp(body(.hello(deviceName: "Phone"))))
        e.pump()
        XCTAssertEqual(e.rFrames, [.message(.hello(deviceName: "Mac"))])
        XCTAssertEqual(e.iFrames, [.message(.hello(deviceName: "Phone"))])
    }

    func testDeclineLeavesNothingTrustedAndCloses() {
        var e = ends(mode: .pair, receiverTrusts: false, phoneTrusts: false)
        e.initiator.start()
        e.pump()
        e.responder.sendVerdict(.pairing)
        e.pump()
        _ = e.initiator.confirmPairing()
        e.responder.declinePairing()
        e.pump()
        XCTAssertTrue(e.iEvents.contains(.declined))
        XCTAssertTrue(isClosed(e.iEvents))
        XCTAssertFalse(e.initiator.isEstablished || e.responder.isEstablished)
        XCTAssertFalse(e.iEvents.contains { if case .established = $0 { return true }; return false })
    }

    func testTrustedReconnectNeedsNoQuestion() {
        var e = ends()
        e.initiator.start()
        e.pump()
        guard case .peerIdentified(_, let mode)? = e.rEvents.last else { return XCTFail() }
        XCTAssertEqual(mode, .reconnect)
        XCTAssertNil(e.responder.sendVerdict(.accepted), "no code to show")
        e.pump()
        XCTAssertTrue(e.initiator.isEstablished && e.responder.isEstablished)
        XCTAssertFalse((e.iEvents + e.rEvents).contains { if case .pairingCode = $0 { return true }; return false })
        XCTAssertTrue(e.iEvents.contains { if case .established(_, false) = $0 { return true }; return false })
        XCTAssertTrue(e.rEvents.contains { if case .established(_, false) = $0 { return true }; return false })
    }

    /// The iPhone still knows the receiver, but the receiver forgot the iPhone: no link.
    func testReceiverThatForgotTheIPhoneDoesNotUseTheLink() {
        var e = ends(receiverTrusts: false)
        e.initiator.start()
        e.pump()
        e.responder.sendVerdict(.accepted)
        e.pump()
        XCTAssertTrue(isClosed(e.iEvents))
        XCTAssertFalse(e.initiator.isEstablished)
        XCTAssertFalse(e.responder.isEstablished, "the iPhone never gets the receiver's ready")
        XCTAssertFalse(e.responder.sendApp(body(.hello(deviceName: "x"))))
    }

    func testUnknownReceiverIsRefusedAndNothingIsSent() {
        var e = ends(phoneTrusts: false)
        e.initiator.start()
        e.pump()
        e.responder.sendVerdict(.unknown)
        e.pump()
        XCTAssertTrue(e.iEvents.contains(.refused(.unknown)))
        XCTAssertTrue(isClosed(e.iEvents))
        XCTAssertFalse(e.responder.sendApp(body(.hello(deviceName: "x"))), "no app message to an unknown device")
        XCTAssertFalse(e.initiator.sendApp(body(.hello(deviceName: "x"))))
    }

    /// A trusted iPhone was chosen by its fingerprint: another key answering is refused.
    func testOtherIPhoneThanTheChosenOneIsRefused() {
        var e = ends(expectedPhoneKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        e.initiator.start()
        e.pump()
        e.responder.sendVerdict(.accepted)
        e.pump()
        XCTAssertTrue(isClosed(e.iEvents))
        XCTAssertFalse(e.initiator.isEstablished)
    }

    // MARK: Build 32 hardening

    /// Both iPhones are paired here; the one that answers is not the one chosen: the reconnect fails.
    func testB32_TrustedButDifferentIPhoneThanExpectedIsRefused() {
        let chosen = Curve25519.Signing.PrivateKey(), other = Curve25519.Signing.PrivateKey()
        let trusted: Set<Data> = [chosen.publicKey.rawRepresentation, other.publicKey.rawRepresentation]
        let wire = SecureWire()
        let i = Channel(role: .initiator, mode: .reconnect, identity: .init(), name: "Test Mac", kind: .mac,
                        receiverID: "R-1", expectedPeerKey: chosen.publicKey.rawRepresentation,
                        isTrusted: { trusted.contains($0) },
                        transport: { frame, done in wire.push(frame, .toResponder); done(nil) })
        let r = Channel(role: .responder, identity: other, name: "Other iPhone", kind: .iphone, receiverID: nil,
                        isTrusted: { _ in true },
                        transport: { frame, done in wire.push(frame, .toInitiator); done(nil) })
        var e = Ends(initiator: i, responder: r, wire: wire)
        e.initiator.start()
        e.pump()
        e.responder.sendVerdict(.accepted)
        e.pump()
        XCTAssertTrue(isClosed(e.iEvents), "\(e.iEvents)")
        XCTAssertFalse(e.initiator.isEstablished)
    }

    /// The service expects the chosen iPhone's key on a reconnect, and none when pairing or without a fingerprint.
    func testB32_ExpectedKeyOnlyForAChosenPairedIPhone() throws {
        let store = CompanionTrustStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("hrc-b32-\(UUID().uuidString)", isDirectory: true))
        defer { store.eraseForTests() }
        let phone = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let device = CompanionTrustedDevice(publicKey: phone, name: "My iPhone", kind: .iphone, receiverID: nil, pairedAt: Date())
        store.trust(device)
        typealias S = CompanionSyncService
        XCTAssertEqual(S.expectedPeerKey(mode: .reconnect, fingerprint: device.fingerprint, store: store), phone)
        XCTAssertNil(S.expectedPeerKey(mode: .pair, fingerprint: device.fingerprint, store: store), "pairing compares the code")
        XCTAssertNil(S.expectedPeerKey(mode: .reconnect, fingerprint: nil, store: store))
        XCTAssertNil(S.expectedPeerKey(mode: .reconnect, fingerprint: "00000000000000ff", store: store))
    }

    /// A send that can't be sealed still gets its one answer, with an error (the upload never waits forever).
    func testB32_FailedSealCallsCompletionOnce() {
        let e = established()
        e.initiator.failSealingForTests = true
        let calls = LockedCalls()
        XCTAssertTrue(e.initiator.sendApp(body(.hello(deviceName: "x"))) { error in calls.add(error) })
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(calls.errors.first is Channel.SendProblem, "\(calls.errors)")
        e.initiator.failSealingForTests = false
        XCTAssertTrue(e.initiator.sendApp(body(.hello(deviceName: "y"))) { error in calls.add(error) })
        XCTAssertEqual(calls.count, 2, "a working send answers once too")
        XCTAssertNil(calls.errors.last ?? nil)
    }

    func testChangedCommitmentIsRefused() {
        var e = ends()
        e.initiator.start()
        e.pump { frame, way in
            // M3 (the receiver's second frame): one byte of its ephemeral key changed.
            guard way == .toResponder, frame.count == 4 + 69, frame[frame.startIndex + 8] == 3 else { return frame }
            var f = frame
            f[f.startIndex + 20] ^= 0x40
            return f
        }
        XCTAssertTrue(isClosed(e.rEvents), "\(e.rEvents)")
        XCTAssertFalse(e.rEvents.contains { if case .peerIdentified = $0 { return true }; return false })
    }

    func testChangedSignatureIsRefused() {
        var e = ends()
        e.initiator.corruptSignatureForTests = true
        e.initiator.start()
        e.pump()
        XCTAssertTrue(isClosed(e.rEvents))
        XCTAssertFalse(e.rEvents.contains { if case .peerIdentified = $0 { return true }; return false })

        var f = ends()
        f.responder.corruptSignatureForTests = true
        f.initiator.start()
        f.pump()
        f.responder.sendVerdict(.accepted)
        f.pump()
        XCTAssertTrue(isClosed(f.iEvents))
        XCTAssertFalse(f.initiator.isEstablished)
    }

    func testChangedTagRepeatReorderAndOversizeAreRefused() {
        // A changed byte.
        var a = established()
        a.initiator.sendApp(body(.hello(deviceName: "one")))
        a.pump { frame, _ in
            var f = frame
            f[f.index(before: f.endIndex)] ^= 0x01
            return f
        }
        XCTAssertTrue(isClosed(a.rEvents))
        XCTAssertTrue(a.rFrames.isEmpty)

        // The same record twice.
        var b = established()
        b.initiator.sendApp(body(.hello(deviceName: "one")))
        let record = b.wire.take(.toResponder)
        XCTAssertEqual(record.count, 1)
        b.rItems += b.responder.ingest(record[0])
        b.rItems += b.responder.ingest(record[0])
        XCTAssertEqual(b.rFrames, [.message(.hello(deviceName: "one"))])
        XCTAssertTrue(isClosed(b.rEvents), "the repeat closes the link")

        // Two records in the wrong order.
        var c = established()
        c.initiator.sendApp(body(.hello(deviceName: "one")))
        c.initiator.sendApp(body(.hello(deviceName: "two")))
        let two = c.wire.take(.toResponder)
        c.rItems += c.responder.ingest(two[1])
        c.rItems += c.responder.ingest(two[0])
        XCTAssertTrue(c.rFrames.isEmpty)
        XCTAssertTrue(isClosed(c.rEvents))

        // A length over the limit, once trusted and in the handshake.
        var d = established()
        var big = UInt32(HiResSecure.maxRecordBody + 1).bigEndian
        d.rItems += d.responder.ingest(Data(bytes: &big, count: 4))
        XCTAssertTrue(isClosed(d.rEvents))
        let phone = Channel(role: .responder, identity: .init(), name: "P", kind: .iphone, receiverID: nil,
                            isTrusted: { _ in true }, transport: { _, done in done(nil) })
        var hs = UInt32(HiResSecure.maxHandshakeBody + 1).bigEndian
        var start = Data(bytes: &hs, count: 4)
        start.append(UInt8(ascii: "H"))
        XCTAssertTrue(isClosed(phone.ingest(start).compactMap { if case .event(let e) = $0 { return e }; return nil }))
    }

    /// A device in the middle has to run a handshake of its own with each side: the two codes differ.
    func testDeviceInTheMiddleGetsDifferentCodes() {
        for _ in 0..<5 {
            let attacker = Curve25519.Signing.PrivateKey()
            var left = ends(mode: .pair, phoneKey: attacker, receiverTrusts: false, phoneTrusts: false)
            var right = ends(mode: .pair, receiverKey: attacker, receiverTrusts: false, phoneTrusts: false)
            left.initiator.start()
            left.pump()
            let attackerCodeLeft = left.responder.sendVerdict(.pairing)
            left.pump()
            right.initiator.start()
            right.pump()
            let phoneCode = right.responder.sendVerdict(.pairing)
            right.pump()
            guard case .pairingCode(let receiverCode, _)? = left.iEvents.last else { return XCTFail() }
            XCTAssertEqual(attackerCodeLeft, receiverCode)
            XCTAssertNotEqual(receiverCode, phoneCode, "the Mac and the iPhone show different codes")
        }
        // The code follows the handshake: the same transcript gives the same digits, another one other digits.
        let t1 = Data(repeating: 7, count: 32), t2 = Data(repeating: 8, count: 32)
        XCTAssertEqual(HiResSecure.pairingCode(transcript: t1), HiResSecure.pairingCode(transcript: t1))
        XCTAssertNotEqual(HiResSecure.pairingCode(transcript: t1), HiResSecure.pairingCode(transcript: t2))
    }

    /// The 6 digits come from M1–M3 only. The identity keys are sent after M3, so if they were in the code a
    /// device in the middle could try new keys until both screens matched. Whatever keys the two sides use,
    /// both show the code made from the handshake that went over the wire.
    func testPairingCodeComesFromTheHandshakeOnly() {
        for _ in 0..<5 {
            var e = ends(mode: .pair, receiverKey: .init(), phoneKey: .init(), receiverTrusts: false, phoneTrusts: false)
            e.initiator.start()
            e.pump()
            let phoneCode = e.responder.sendVerdict(.pairing)
            e.pump()
            guard case .pairingCode(let receiverCode, _)? = e.iEvents.last else { return XCTFail("\(e.iEvents)") }
            XCTAssertEqual(phoneCode, receiverCode, "one channel pair: the same code on both")

            // M1 and M3 went to the iPhone, M2 to the Mac; each frame is a 4-byte length and the body.
            let toPhone = e.wire.sentFrames(.toResponder), toMac = e.wire.sentFrames(.toInitiator)
            let m1 = Data(toPhone[0].dropFirst(4)), m2 = Data(toMac[0].dropFirst(4)), m3 = Data(toPhone[1].dropFirst(4))
            XCTAssertEqual([m1, m2, m3].map { $0[$0.startIndex + 4] }, [1, 2, 3], "the three handshake messages")
            let transcript = HiResSecure.transcriptHash(m1: m1, m2: m2, m3: m3)
            XCTAssertEqual(receiverCode, HiResSecure.pairingCode(transcript: transcript),
                           "the code is the handshake's, whatever identity keys were used")
        }
    }

    /// A relay that passes the handshake but swaps the receiver's identity for its own can't: the identity is
    /// sealed with keys the relay doesn't have, and any change fails the tag.
    func testIdentityCannotBeReadOrChangedOnTheWay() {
        var e = ends(mode: .pair, receiverTrusts: false, phoneTrusts: false)
        e.initiator.start()
        e.pump()
        let identityFrame = e.wire.sentFrames(.toResponder)[2]
        XCTAssertNil(identityFrame.range(of: Data("Test Mac".utf8)), "the name is not sent in clear")
        XCTAssertNil(identityFrame.range(of: Data("R-1".utf8)))
    }

    func testSendsFromManyQueuesArriveInOrder() {
        var e = established()
        let perQueue = 50, queues = 8
        let sender = e.initiator
        DispatchQueue.concurrentPerform(iterations: queues) { q in
            for n in 0..<perQueue {
                sender.sendApp(try! CompanionWireMessage.encodeBody(.hello(deviceName: "\(q)-\(n)")))
            }
        }
        e.pump()
        XCTAssertFalse(isClosed(e.rEvents), "every record opened with the next counter")
        let names: [String] = e.rFrames.compactMap { if case .message(.hello(let n)) = $0 { return n }; return nil }
        XCTAssertEqual(names.count, perQueue * queues)
        for q in 0..<queues {
            XCTAssertEqual(names.filter { $0.hasPrefix("\(q)-") }, (0..<perQueue).map { "\(q)-\($0)" }, "queue \(q) in order")
        }
    }

    func testAudioChunksGoThroughSealed() {
        var e = established()
        let id = UUID()
        let chunk = Data((0..<262_144).map { UInt8($0 & 0xFF) })
        XCTAssertTrue(e.responder.sendApp(CompanionWireMessage.audioChunkBody(streamID: id, data: chunk)))
        let sent = e.wire.sentFrames(.toInitiator).last!
        XCTAssertNil(sent.range(of: chunk.prefix(64)), "audio is not sent in clear")
        e.pump()
        XCTAssertEqual(e.iFrames, [.audioChunk(streamID: id, data: chunk)])
    }

    /// An app from Build 30 or before speaks plain JSON first: it is noticed, and nothing is sent to it.
    func testOldPlainPeerIsNoticedAndGetsNothing() {
        let toOld = SecureWire()
        let phone = Channel(role: .responder, identity: .init(), name: "P", kind: .iphone, receiverID: nil,
                            isTrusted: { _ in true }, transport: { frame, done in toOld.push(frame, .toInitiator); done(nil) })
        let hello = try! CompanionWireMessage.encodeFrame(.helloPeer(deviceName: "Old Mac", kind: .mac))
        let events = phone.ingest(hello).compactMap { if case .event(let e) = $0 { return e }; return nil }
        XCTAssertEqual(events, [.oldPeer(name: "Old Mac")])
        XCTAssertTrue(phone.isOldPeer)
        XCTAssertTrue(toOld.sentFrames(.toInitiator).isEmpty)
        XCTAssertFalse(phone.sendApp(body(.hello(deviceName: "x"))))
        XCTAssertTrue(phone.ingest(hello).isEmpty, "held quietly")

        let receiver = Channel(role: .initiator, identity: .init(), name: "M", kind: .mac, receiverID: "R",
                               isTrusted: { _ in true }, transport: { _, done in done(nil) })
        receiver.start()
        let snapshot = try! CompanionWireMessage.encodeFrame(.hello(deviceName: "Old iPhone"))
        let rEvents = receiver.ingest(snapshot).compactMap { if case .event(let e) = $0 { return e }; return nil }
        XCTAssertEqual(rEvents.first, .oldPeer(name: "Old iPhone"))
        XCTAssertTrue(isClosed(rEvents))
    }

    /// 256 KB audio chunks through seal and open.
    func testSealAndOpenSpeedFor256KBChunks() {
        var e = established()
        let chunk = Data(count: 262_144), id = UUID(), count = 64
        let began = Date()
        for _ in 0..<count {
            e.responder.sendApp(CompanionWireMessage.audioChunkBody(streamID: id, data: chunk))
        }
        e.pump()
        let seconds = Date().timeIntervalSince(began)
        XCTAssertEqual(e.iFrames.count, count)
        let mbps = Double(count) * 0.262_144 / seconds
        print("Build31 seal+open: \(count) x 256 KB in \(String(format: "%.3f", seconds)) s = \(String(format: "%.0f", mbps)) MB/s")
        XCTAssertGreaterThan(mbps, 20, "far above the 1.5–20 MB/s a hi-res file needs")
    }
}

final class Build31PairingPolicyTests: XCTestCase {
    typealias S = CompanionSyncService

    func testIPhoneAnswers() {
        XCTAssertEqual(S.phoneVerdict(mode: .reconnect, trusted: true, windowOpen: false, otherPairing: false), .accepted)
        XCTAssertEqual(S.phoneVerdict(mode: .reconnect, trusted: false, windowOpen: true, otherPairing: false), .unknown,
                       "an unknown device never pairs by itself")
        XCTAssertEqual(S.phoneVerdict(mode: .pair, trusted: false, windowOpen: false, otherPairing: false), .notOpen,
                       "only while Hi-Res Connect is open on the iPhone")
        XCTAssertEqual(S.phoneVerdict(mode: .pair, trusted: false, windowOpen: true, otherPairing: true), .busy,
                       "one pairing at a time")
        XCTAssertEqual(S.phoneVerdict(mode: .pair, trusted: true, windowOpen: true, otherPairing: false), .pairing)
    }

    func testTrustedIPhoneIsChosenEvenWhenAnUnknownOneSortsFirst() {
        let unknown = CompanionNearbyPhone(id: "a", name: "A iPhone", fingerprint: "00000000000000aa", isOutdated: false, isPaired: false)
        let old = CompanionNearbyPhone(id: "b", name: "B iPhone", fingerprint: nil, isOutdated: true, isPaired: false)
        let mine = CompanionNearbyPhone(id: "c", name: "C iPhone", fingerprint: "00000000000000cc", isOutdated: false, isPaired: true)
        XCTAssertEqual(S.autoConnectChoice([unknown, old, mine], refused: []), mine)
        XCTAssertNil(S.autoConnectChoice([unknown, old], refused: []), "never an unknown iPhone by itself")
        XCTAssertNil(S.autoConnectChoice([mine], refused: ["00000000000000cc"]), "not again after it turned us away")
        XCTAssertEqual(S.receiverStatusText(phones: [unknown], refused: [], pairingWith: nil, connectedTo: nil),
                       "A iPhone found. Tap Pair… to connect.")
    }

    // MARK: Build 32: the receiver's status line comes from one function

    func testB32_ReceiverStatusText() {
        let a = CompanionNearbyPhone(id: "a", name: "A iPhone", fingerprint: "00000000000000aa", isOutdated: false, isPaired: false)
        let b = CompanionNearbyPhone(id: "b", name: "B iPhone", fingerprint: "00000000000000bb", isOutdated: false, isPaired: false)
        let old = CompanionNearbyPhone(id: "o", name: "Old iPhone", fingerprint: nil, isOutdated: true, isPaired: false)
        let mine = CompanionNearbyPhone(id: "m", name: "My iPhone", fingerprint: "00000000000000cc", isOutdated: false, isPaired: true)
        func text(_ phones: [CompanionNearbyPhone], refused: Set<String> = [], pairing: String? = nil,
                  connected: String? = nil, fallback: String? = nil) -> String {
            S.receiverStatusText(phones: phones, refused: refused, pairingWith: pairing, connectedTo: connected, fallback: fallback)
        }
        XCTAssertEqual(text([]), "Searching for iPhone on Wi-Fi…")
        XCTAssertEqual(text([], fallback: "Waiting for Local Network…"), "Waiting for Local Network…",
                       "with nothing in view, the caller's own step is said")
        XCTAssertEqual(text([a]), "A iPhone found. Tap Pair… to connect.")
        XCTAssertEqual(text([a, b]), "iPhones found. Tap Pair… next to yours.")
        XCTAssertEqual(text([old]), "Old iPhone needs the latest Apex Hi-Res Player.")
        XCTAssertEqual(text([old, old]), "The iPhones nearby need the latest Apex Hi-Res Player.")
        XCTAssertEqual(text([old, a]), "A iPhone found. Tap Pair… to connect.", "the one that can pair is named")
        XCTAssertEqual(text([a, mine]), "Connecting to My iPhone…", "a paired iPhone in view: it connects by itself")
        XCTAssertEqual(text([mine], fallback: "Reconnecting to My iPhone…"), "Reconnecting to My iPhone…")
        XCTAssertEqual(text([mine], refused: ["00000000000000cc"]), "No paired iPhone found")
        XCTAssertEqual(text([a], pairing: "A iPhone"), "Pairing with A iPhone…")
        XCTAssertEqual(text([a], connected: "A iPhone"), "Connected to A iPhone")
        for misleading in ["Searching for iPhone on Wi-Fi…", "Reconnecting to iPhone…", "Reconnecting local network…"] {
            XCTAssertEqual(text([a], fallback: misleading), "A iPhone found. Tap Pair… to connect.",
                           "never \(misleading) while an unpaired iPhone is in view and no paired one is")
        }
    }

    func testB32_IPhoneHeaderIsReadyNotSearching() {
        let none = S.phoneIdleHeader(pairedCount: 0, status: S.phoneReadyText)
        XCTAssertEqual(none.title, "Ready to Connect")
        XCTAssertEqual(none.subtitle, "On the Mac or iPad, open Hi-Res Connect and tap Pair…")
        let paired = S.phoneIdleHeader(pairedCount: 2, status: S.phoneReadyText)
        XCTAssertEqual(paired.title, "Ready to Connect")
        XCTAssertTrue(paired.subtitle.hasPrefix("Waiting for your paired Mac or iPad"), paired.subtitle)
        XCTAssertEqual(S.phoneIdleHeader(pairedCount: 0, status: "Waiting for Local Network…").subtitle,
                       "Waiting for Local Network…", "a problem the status reports is kept")
    }

    @MainActor
    func testB32_PairTapWithoutAnAddressSaysSo() {
        let store = CompanionTrustStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("hrc-b32-\(UUID().uuidString)", isDirectory: true))
        defer { store.eraseForTests() }
        let mac = S(loopback: .init(isReceiver: true, deviceName: "Mac Z", kind: .mac, receiverID: "Z-1",
                                    senderEndpoint: nil, trustStore: store))
        XCTAssertEqual(mac.pair(withPhone: "gone"), .notFound)
        XCTAssertNil(mac.pairingStartPhoneID, "no \"Connecting…\" for nothing")
        XCTAssertEqual(mac.pairingNotice, S.pairingNotFoundText(phoneName: "The iPhone"))
    }

    func testBonjourRecordTellsTheFingerprintAndOldApps() {
        let new = S.phoneInfo(name: "Phone", txt: ["hrc": "1", "fp": "0123456789ABCDEF"])
        XCTAssertEqual(new.fingerprint, "0123456789abcdef")
        XCTAssertFalse(new.outdated)
        XCTAssertTrue(S.phoneInfo(name: "Phone", txt: nil).outdated, "Build 30 has no TXT record")
        XCTAssertNil(S.phoneInfo(name: "Phone", txt: ["hrc": "1", "fp": "xyz"]).fingerprint)
        XCTAssertNil(S.phoneInfo(name: "Phone", txt: ["hrc": "1", "fp": "0123456789abcdef00"]).fingerprint)
    }

    func testOfferedFileLimits() {
        let gb: Int64 = 1 << 30
        XCTAssertNil(S.incomingOfferRefusal(fileExtension: "flac", fileSize: 30_000_000, freeBytes: 10 * gb))
        XCTAssertNil(S.incomingOfferRefusal(fileExtension: "DSF", fileSize: 30_000_000, freeBytes: nil))
        XCTAssertEqual(S.incomingOfferRefusal(fileExtension: "exe", fileSize: 10, freeBytes: 10 * gb), "type")
        XCTAssertEqual(S.incomingOfferRefusal(fileExtension: "flac/../x", fileSize: 10, freeBytes: 10 * gb), "type")
        XCTAssertEqual(S.incomingOfferRefusal(fileExtension: "fla.c", fileSize: 10, freeBytes: 10 * gb), "type")
        XCTAssertEqual(S.incomingOfferRefusal(fileExtension: "", fileSize: 10, freeBytes: 10 * gb), "type")
        XCTAssertEqual(S.incomingOfferRefusal(fileExtension: "flac", fileSize: 0, freeBytes: 10 * gb), "size")
        XCTAssertEqual(S.incomingOfferRefusal(fileExtension: "flac", fileSize: -5, freeBytes: 10 * gb), "size")
        XCTAssertEqual(S.incomingOfferRefusal(fileExtension: "flac", fileSize: gb, freeBytes: gb + 100), "space",
                       "the margin stays free")
        XCTAssertNil(S.incomingOfferRefusal(fileExtension: "flac", fileSize: gb, freeBytes: gb + S.receiveFreeSpaceMarginBytes))
    }

    func testTrustStoreKeepsItsKeyIsPrivateAndSurvivesASettingsReset() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hrc-store-\(UUID().uuidString)")
        let store = CompanionTrustStore(directory: folder)
        defer { store.eraseForTests() }
        let key = try store.identityKey().publicKey.rawRepresentation
        let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        store.trust(CompanionTrustedDevice(publicKey: other, name: "Mac", kind: .mac, receiverID: "R", pairedAt: Date()))
        XCTAssertTrue(store.isTrusted(other))

        let again = CompanionTrustStore(directory: folder)
        XCTAssertEqual(try again.identityKey().publicKey.rawRepresentation, key, "the same identity after a restart")
        XCTAssertEqual(again.trustedDevices.map(\.name), ["Mac"])
        XCTAssertEqual(again.fingerprint?.count, 16)

        let values = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        let fileValues = try folder.appendingPathComponent("identity.key").resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(fileValues.isExcludedFromBackup, true)

        // Reset to Recommended Defaults leaves pairings alone (they are not settings).
        let s = AppSettings.shared
        let saved = s.backupValues()
        let profileID = s.eqProfileID, overrides = s.transmitterOverrides
        s.resetToRecommendedDefaults()
        s.apply(backup: saved)
        s.eqProfileID = profileID
        s.transmitterOverrides = overrides
        XCTAssertTrue(CompanionTrustStore(directory: folder).isTrusted(other))
        XCTAssertNil(saved.keys.first { $0.lowercased().contains("pair") || $0.lowercased().contains("trust") },
                     "nothing of the pairing is in a settings backup")

        again.remove(fingerprint: HiResSecure.fingerprint(of: other))
        XCTAssertFalse(CompanionTrustStore(directory: folder).isTrusted(other))
    }

    func testRefusalTextsArePlain() {
        XCTAssertTrue(S.refusalText(.unknown, phoneName: "Test iPhone").contains("Pair…"))
        XCTAssertTrue(S.refusalText(.notOpen, phoneName: "Test iPhone").hasPrefix("Open Hi-Res Connect"))
        XCTAssertTrue(S.outdatedText(name: "Old Mac", otherIsPhone: false).contains("older Apex Hi-Res Player"))
    }
}
