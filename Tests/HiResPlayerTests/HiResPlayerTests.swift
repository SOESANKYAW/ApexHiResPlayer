import XCTest
import AVFoundation
import UIKit
@testable import HiResPlayer

final class HiResPlayerTests: XCTestCase {

    func testEarPodsUSBCAndTransmitterClassificationPreventsDoPGlitches() {
        let earpods = OutputKind.classify(portType: .usbAudio, name: "EarPods", uid: "apple-earpods-usbc")
        XCTAssertEqual(earpods, .earPodsUSBC)
        XCTAssertFalse(earpods.supportsHighRates, "Apple USB-C EarPods cap at 48 kHz and must never probe 176.4/192 kHz DoP")
        XCTAssertEqual(PlayerController.dsdTargetRate(settings: .shared, kind: earpods), 44_100)

        let btDongle = OutputKind.classify(portType: .usbAudio, name: "FiiO BT11", uid: "fiio-bt11")
        XCTAssertEqual(btDongle, .bluetoothTransmitter)
        XCTAssertFalse(btDongle.supportsHighRates)
        XCTAssertTrue(btDongle.isLossyWireless)

        let extDAC = OutputKind.classify(portType: .usbAudio, name: "Topping D90SE USB DAC", uid: "topping-d90")
        XCTAssertEqual(extDAC, .usbDAC)
        XCTAssertTrue(extDAC.supportsHighRates)
    }

    func testDTSInWAVSyncWordDetectorBlocksWhiteNoise() throws {
        let tmpDir = FileManager.default.temporaryDirectory
        let dtsURL = tmpDir.appendingPathComponent("dts_test_\(UUID().uuidString).wav")
        let pcmURL = tmpDir.appendingPathComponent("pcm_test_\(UUID().uuidString).wav")
        defer {
            try? FileManager.default.removeItem(at: dtsURL)
            try? FileManager.default.removeItem(at: pcmURL)
        }

        func makeWAVHeader(payload: [UInt8]) -> Data {
            var bytes: [UInt8] = []
            bytes += Array("RIFF".utf8)
            let riffSize = UInt32(36 + payload.count)
            withUnsafeBytes(of: riffSize.littleEndian) { bytes.append(contentsOf: $0) }
            bytes += Array("WAVEfmt ".utf8)
            withUnsafeBytes(of: UInt32(16).littleEndian) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(1).littleEndian) { bytes.append(contentsOf: $0) }   // PCM tag
            withUnsafeBytes(of: UInt16(2).littleEndian) { bytes.append(contentsOf: $0) }   // Stereo
            withUnsafeBytes(of: UInt32(44100).littleEndian) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(176400).littleEndian) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(4).littleEndian) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(16).littleEndian) { bytes.append(contentsOf: $0) }  // 16-bit
            bytes += Array("data".utf8)
            withUnsafeBytes(of: UInt32(payload.count).littleEndian) { bytes.append(contentsOf: $0) }
            bytes += payload
            return Data(bytes)
        }

        var dtsPayload = [UInt8](repeating: 0, count: 512)
        let sync: [UInt8] = [0xFF, 0x1F, 0x00, 0xE8]
        for offset in [0, 64, 128, 192] {
            dtsPayload.replaceSubrange(offset..<(offset + 4), with: sync)
        }
        try makeWAVHeader(payload: dtsPayload).write(to: dtsURL)
        try makeWAVHeader(payload: [UInt8](repeating: 0x00, count: 512)).write(to: pcmURL)

        XCTAssertTrue(CompressedWAVCheck.isDTS(dtsURL))
        XCTAssertFalse(CompressedWAVCheck.isDTS(pcmURL))
    }

    func testDSDToPCMConverterDecimatesCleanSineWithoutNaNOrDCShift() {
        // Modulate 40 ms of 1 kHz sine at DSD64 (2,822,400 Hz = 352,800 bytes/sec per channel)
        let dsdRate = 2_822_400.0
        let packets = 14_112
        var interleaved = [UInt8](repeating: 0, count: packets * 2)
        var integrator = 0.0
        for p in 0..<packets {
            var byte: UInt8 = 0
            for bit in 0..<8 {
                let sampleIdx = Double(p * 8 + bit)
                let x = 0.5 * sin(2.0 * .pi * 1000.0 * sampleIdx / dsdRate)
                integrator += x - (integrator >= 0 ? 1.0 : -1.0)
                let outBit: UInt8 = integrator >= 0 ? 1 : 0
                byte = (byte << 1) | outBit
            }
            interleaved[p * 2] = byte
            interleaved[p * 2 + 1] = byte
        }

        // 3 halfband stages: 2,822,400 / 8 = 352.8 kHz -> 176.4 -> 88.2 -> 44.1 kHz
        let converter = DSDToPCMConverter(channels: 2, halfbandStages: 3, gain: 1.0)
        var output: [[Float]] = [[], []]
        interleaved.withUnsafeBufferPointer { buf in
            converter.process(interleaved: buf.baseAddress!, packets: packets, lsbFirst: false, into: &output)
        }

        XCTAssertGreaterThan(output[0].count, 1000)
        let steady = Array(output[0].suffix(800))
        let peak = steady.map { abs($0) }.max() ?? 0
        let mean = steady.reduce(0, +) / Float(steady.count)
        XCTAssertGreaterThan(peak, 0.20)
        XCTAssertLessThan(peak, 0.85)
        XCTAssertLessThan(abs(mean), 0.02)
    }

    func testMyanmarZawgyiConversionAndVerifiedSafeAtomicWriter() throws {
        let zawgyi = "\u{1031}\u{1019}\u{102C}\u{1004}\u{1039}"
        let expectedUnicode = "\u{1019}\u{1031}\u{102C}\u{1004}\u{103A}"
        if Myanmar.canConvert {
            XCTAssertEqual(Myanmar.fixed(zawgyi), expectedUnicode)
        }

        let validURL = FileManager.default.temporaryDirectory.appendingPathComponent("safe_write_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: validURL) }
        XCTAssertTrue(SafeAtomicWriter.write(Data("{\"ok\":true}".utf8), to: validURL, label: "unit test"))

        // Writing onto a path where a regular file blocks directory creation must fail cleanly without crashing
        let blockerFile = FileManager.default.temporaryDirectory.appendingPathComponent("blocker_\(UUID().uuidString)")
        try Data("x".utf8).write(to: blockerFile)
        defer { try? FileManager.default.removeItem(at: blockerFile) }
        let impossibleURL = blockerFile.appendingPathComponent("nested/out.json")
        XCTAssertFalse(SafeAtomicWriter.write(Data("test".utf8), to: impossibleURL, label: "blocked path"))
    }

    func testAllPrimarySFSymbolsExistOnRuntimeOS() {
        let symbols = [
            "square.stack.fill", "magnifyingglass", "slider.horizontal.3",
            "play.fill", "pause.fill", "backward.fill", "forward.fill",
            "quote.bubble", "shuffle", "repeat", "repeat.1",
            "moon.zzz", "moon.stars.fill", "list.bullet",
            "heart", "heart.fill", "ellipsis.circle.fill",
            "waveform", "checkmark.seal.fill", "dot.radiowaves.left.and.right",
            "exclamationmark.triangle.fill", "folder.badge.gearshape",
            "doc.badge.plus", "folder.badge.plus", "wifi", "arrow.clockwise",
            "arrow.counterclockwise", "externaldrive.badge.exclamationmark", "hifispeaker.2",
            "iphone.radiowaves.left.and.right", "iphone.slash", "play.circle.fill", "pause.circle.fill",
            "desktopcomputer", "arrow.up.left.and.arrow.down.right", "xmark.circle.fill",
            "bolt.horizontal.fill", "iphone", "quote.bubble.fill",
            "ipad", "chevron.up.chevron.down", "hifispeaker.2.fill",
            "minus.circle.fill", "plus.circle.fill",
            // Merged from the original's testCoreAppSFSymbolsExist
            "waveform.path.ecg", "moon.zzz.fill", "doc.on.clipboard", "slider.vertical.3",
            "lightbulb", "heart.slash", "music.note"
        ]
        for sym in symbols {
            XCTAssertNotNil(UIImage(systemName: sym), "Missing SF Symbol on runtime OS: \(sym)")
        }
    }

    func testFiveThousandTrackIndexedSearchCompletesUnder15Milliseconds() {
        var tracks: [Track] = []
        tracks.reserveCapacity(5000)
        for idx in 1...5000 {
            var t = Track(
                relativePath: "Album_\(idx % 200)/Track_\(idx).flac",
                fileSize: 35_000_000,
                modified: Date(),
                title: idx == 4242 ? " Goldberg Variations Aria 24-192 " : "Symphony Movement \(idx)",
                artist: idx % 10 == 0 ? "Glenn Gould" : " Berliner Philharmoniker ",
                album: "Studio Master Vol \(idx % 200)",
                duration: 245,
                sampleRate: 192_000,
                bitDepth: 24,
                channels: 2,
                formatName: "FLAC"
            )
            t.rebuildSearchKey()
            tracks.append(t)
        }

        let start = CFAbsoluteTimeGetCurrent()
        let folded = "goldberg".folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let matches = tracks.filter { $0.matchesNormalizedQuery(folded) }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        XCTAssertEqual(matches.count, 1)
        XCTAssertLessThan(elapsedMs, 15.0, "5,000-track indexed search took \(elapsedMs) ms (budget < 15 ms)")
    }

    func testCompanionWireFramingRoundTripAndAnchorInterpolation() throws {
        let lyrics = CompanionLyricsPayload(
            isSynced: true,
            source: "Track1.lrc",
            lines: [
                CompanionLyricLine(id: 0, time: 12.5, text: "Ticking away the moments"),
                CompanionLyricLine(id: 1, time: 18.0, text: "Fritter and waste the hours"),
            ]
        )
        let snap = CompanionNowPlayingSnapshot(
            deviceName: "iPhone",
            trackHash: "Album/Track1.flac|art1",
            title: "Time",
            artist: "Pink Floyd",
            album: "The Dark Side of the Moon",
            qualityLabel: "Hi-Res Lossless",
            formatDetail: "24-bit · 96 kHz · FLAC",
            routeSummary: "MacBook Pro Speakers · Bit-perfect · 96 kHz",
            isPlaying: true,
            duration: 413.0,
            anchorPosition: 100.0,
            anchorTimestamp: 1_700_000_000.0,
            shuffle: true,
            repeatMode: .all,
            isDirectHiResStream: true,
            isBitPerfect: true,
            artworkJPEG: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            lyrics: lyrics
        )
        XCTAssertEqual(snap.interpolatedPosition(at: 1_700_000_012.5), 112.5, accuracy: 1e-6)

        var paused = snap
        paused.isPlaying = false
        XCTAssertEqual(paused.interpolatedPosition(at: 1_700_000_050.0), 100.0, accuracy: 1e-6)

        var stream = Data()
        try stream.append(CompanionWireMessage.encodeFrame(.snapshot(snap)))
        try stream.append(CompanionWireMessage.encodeFrame(.command(.seek(220.5))))
        let decoded = CompanionWireMessage.extractFrames(from: &stream)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertTrue(stream.isEmpty)
        XCTAssertEqual(decoded[0], .snapshot(snap))
        XCTAssertEqual(decoded[1], .command(.seek(220.5)))
    }

    func testCompanionBinaryAudioChunkAndDirectOfferWireFraming() throws {
        let streamID = UUID()
        let offer = CompanionDirectTrackOffer(
            streamID: streamID,
            trackHash: "Teresa/Song.flac|art9",
            cacheKey: "123456_flac_99",
            fileExtension: "flac",
            fileSize: 8192,
            title: "Toki no Nagare ni Mi wo Makase",
            artist: "Teresa Teng",
            album: "Remix",
            formatName: "FLAC",
            formatDetail: "24-bit · 96 kHz · FLAC",
            qualityLabel: "Hi-Res Lossless",
            duration: 249.5,
            sampleRate: 96_000,
            bitDepth: 24,
            channels: 2,
            cueStart: nil,
            cueEnd: nil,
            startPosition: 42.25,
            paused: false
        )
        let rawAudioA = Data((0..<4096).map { UInt8($0 & 0xFF) })
        let rawAudioB = Data((0..<4096).map { UInt8(($0 * 7) & 0xFF) })
        let state = CompanionMacPlaybackState(
            streamID: streamID,
            isPlaying: true,
            position: 43.0,
            duration: 249.5,
            outputRate: 96_000,
            isBitPerfect: true,
            isDoP: false,
            routeSummary: "MacBook Pro Speakers · Bit-perfect · 96 kHz"
        )

        var combined = Data()
        try combined.append(CompanionWireMessage.encodeFrame(.directStreamStart(offer)))
        combined.append(CompanionWireMessage.encodeAudioChunk(streamID: streamID, data: rawAudioA))
        combined.append(CompanionWireMessage.encodeAudioChunk(streamID: streamID, data: rawAudioB))
        try combined.append(CompanionWireMessage.encodeFrame(.macPlaybackState(state)))
        try combined.append(CompanionWireMessage.encodeFrame(.directStreamEnd(streamID)))

        // Trickle feed across arbitrary chunk boundaries to verify zero framing desync
        var rolling = Data()
        var decoded: [CompanionWireFrame] = []
        var cursor = combined.startIndex
        while cursor < combined.endIndex {
            let next = combined.index(cursor, offsetBy: 137, limitedBy: combined.endIndex) ?? combined.endIndex
            rolling.append(combined[cursor..<next])
            decoded.append(contentsOf: CompanionWireMessage.extractWireFrames(from: &rolling))
            cursor = next
        }

        XCTAssertTrue(rolling.isEmpty)
        XCTAssertEqual(decoded.count, 5)
        XCTAssertEqual(decoded[0], .message(.directStreamStart(offer)))
        XCTAssertEqual(decoded[1], .audioChunk(streamID: streamID, data: rawAudioA))
        XCTAssertEqual(decoded[2], .audioChunk(streamID: streamID, data: rawAudioB))
        XCTAssertEqual(decoded[3], .message(.macPlaybackState(state)))
        XCTAssertEqual(decoded[4], .message(.directStreamEnd(streamID)))
    }

    func testCompanionLyricsPayloadBinarySearchActiveLine() {
        let payload = CompanionLyricsPayload(
            isSynced: true,
            source: "Test.lrc",
            lines: [
                CompanionLyricLine(id: 0, time: 10.0, text: "Line 1"),
                CompanionLyricLine(id: 1, time: 20.0, text: "Line 2"),
                CompanionLyricLine(id: 2, time: 30.0, text: "Line 3"),
            ]
        )
        XCTAssertNil(payload.activeLine(at: 5.0))
        XCTAssertEqual(payload.activeLine(at: 10.0), 0)
        XCTAssertEqual(payload.activeLine(at: 19.9), 0)
        XCTAssertEqual(payload.activeLine(at: 20.0), 1)
        XCTAssertEqual(payload.activeLine(at: 25.4), 1)
        XCTAssertEqual(payload.activeLine(at: 99.0), 2)

        let plain = CompanionLyricsPayload(isSynced: false, source: "Tags", lines: [
            CompanionLyricLine(id: 0, time: nil, text: "Plain verse"),
        ])
        XCTAssertNil(plain.activeLine(at: 10.0))
    }

    func testCompanionHelloPeerAndMultiReceiverMetadataWireRoundTrip() throws {
        let ipadPeer = CompanionPeerInfo(id: "p-ipad", name: "Test iPad Pro", kind: .ipad)
        let macPeer = CompanionPeerInfo(id: "p-mac", name: "MacBook Pro", kind: .mac)
        let iphonePeer = CompanionPeerInfo(id: "p-phone", name: "iPhone", kind: .iphone)
        XCTAssertEqual(ipadPeer.symbolName, "ipad")
        XCTAssertEqual(macPeer.symbolName, "desktopcomputer")
        XCTAssertEqual(iphonePeer.symbolName, "iphone")

        var snap = CompanionNowPlayingSnapshot(
            deviceName: "iPhone",
            trackHash: "Album/Track.flac|art1",
            title: "Song",
            artist: "Artist",
            album: "Album",
            qualityLabel: "Hi-Res Lossless",
            routeSummary: "Test iPad Pro · 48 kHz",
            isPlaying: true,
            duration: 210,
            anchorPosition: 12.0,
            anchorTimestamp: 1_700_000_000.0,
            isDirectHiResStream: true,
            activeDirectReceiverName: "Test iPad Pro",
            isBitPerfect: false
        )
        snap.shuffle = false

        var buffer = Data()
        try buffer.append(CompanionWireMessage.encodeFrame(.helloPeer(deviceName: "Test iPad Pro", kind: .ipad)))
        try buffer.append(CompanionWireMessage.encodeFrame(.hello(deviceName: "MacBook Pro")))
        try buffer.append(CompanionWireMessage.encodeFrame(.snapshot(snap)))

        let messages = CompanionWireMessage.extractFrames(from: &buffer)
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(messages.count, 3)
        XCTAssertEqual(messages[0], .helloPeer(deviceName: "Test iPad Pro", kind: .ipad))
        XCTAssertEqual(messages[1], .hello(deviceName: "MacBook Pro"))
        XCTAssertEqual(messages[2], .snapshot(snap))
    }

    func testCompanionMultiRoomClockSyncAndStartSyncedWireFraming() throws {
        let pingID = UUID()
        let streamID = UUID()
        let offer = CompanionDirectTrackOffer(
            streamID: streamID,
            trackHash: "Album/Sync.flac|art2",
            cacheKey: "999_flac_2",
            fileExtension: "flac",
            fileSize: 4096,
            title: "Sync Song",
            artist: "Artist",
            album: "Album",
            formatName: "FLAC",
            formatDetail: "24-bit · 96 kHz · FLAC",
            qualityLabel: "Hi-Res Lossless",
            duration: 180.0,
            sampleRate: 96_000,
            bitDepth: 24,
            channels: 2,
            cueStart: nil,
            cueEnd: nil,
            startPosition: 25.0,
            paused: false,
            waitForSyncStart: true
        )

        var stream = Data()
        try stream.append(CompanionWireMessage.encodeFrame(.clockPing(id: pingID, senderEpoch: 1000.0)))
        try stream.append(CompanionWireMessage.encodeFrame(.clockPong(id: pingID, senderEpoch: 1000.0, receiverEpoch: 1001.25)))
        try stream.append(CompanionWireMessage.encodeFrame(.directStreamStart(offer)))
        try stream.append(CompanionWireMessage.encodeFrame(.directStreamReady(streamID)))
        try stream.append(CompanionWireMessage.encodeFrame(.directControl(.startSynced(position: 25.0, atLocalEpoch: 1002.6))))
        try stream.append(CompanionWireMessage.encodeFrame(.command(.joinDirectHiRes)))
        try stream.append(CompanionWireMessage.encodeFrame(.command(.leaveDirectHiRes)))

        let msgs = CompanionWireMessage.extractFrames(from: &stream)
        XCTAssertTrue(stream.isEmpty)
        XCTAssertEqual(msgs.count, 7)
        XCTAssertEqual(msgs[0], .clockPing(id: pingID, senderEpoch: 1000.0))
        XCTAssertEqual(msgs[1], .clockPong(id: pingID, senderEpoch: 1000.0, receiverEpoch: 1001.25))
        XCTAssertEqual(msgs[2], .directStreamStart(offer))
        XCTAssertEqual(msgs[3], .directStreamReady(streamID))
        XCTAssertEqual(msgs[4], .directControl(.startSynced(position: 25.0, atLocalEpoch: 1002.6)))
        XCTAssertEqual(msgs[5], .command(.joinDirectHiRes))
        XCTAssertEqual(msgs[6], .command(.leaveDirectHiRes))
    }

    func testCompanionMultiRoomClockFilterAndMidSongAnchorInterpolation() throws {
        // Reject high-RTT outlier spike (offset +0.850 at 140 ms RTT) and select min-RTT cluster
        let samples: [(offset: Double, rtt: Double)] = [
            (offset: 0.850, rtt: 0.140),
            (offset: 0.120, rtt: 0.004),
            (offset: 0.124, rtt: 0.0044),
            (offset: 0.250, rtt: 0.025),
        ]
        let filtered = CompanionSyncService.selectBestClockOffset(samples: samples)
        XCTAssertNotNil(filtered)
        XCTAssertEqual(filtered?.bestRTT ?? -1, 0.004, accuracy: 1e-6)
        XCTAssertEqual(filtered?.offset ?? -1, 0.1219, accuracy: 0.001)

        // Exact elapsed interpolation + duration clamp on mid-song join
        let joinedPos = CompanionSyncService.interpolatedJoinPosition(
            anchorPosition: 42.15,
            anchorSenderEpoch: 1_700_000_000.0,
            targetSenderEpoch: 1_700_000_000.65,
            duration: 210.0
        )
        XCTAssertEqual(joinedPos, 42.80, accuracy: 1e-6)

        let clampedPos = CompanionSyncService.interpolatedJoinPosition(
            anchorPosition: 209.5,
            anchorSenderEpoch: 1_700_000_000.0,
            targetSenderEpoch: 1_700_000_002.0,
            duration: 210.0
        )
        XCTAssertEqual(clampedPos, 210.0, accuracy: 1e-6)

        // Wire round-trip for resyncMultiRoom + CompanionMacPlaybackState with reportedAtEpoch
        let sid = UUID()
        let stamped = CompanionMacPlaybackState(
            streamID: sid,
            isPlaying: true,
            position: 88.34,
            duration: 240.0,
            outputRate: 96_000,
            isBitPerfect: true,
            isDoP: false,
            routeSummary: "MacBook Pro Speakers",
            reportedAtEpoch: 1_700_000_010.25
        )
        var wire = Data()
        try wire.append(CompanionWireMessage.encodeFrame(.command(.resyncMultiRoom)))
        try wire.append(CompanionWireMessage.encodeFrame(.macPlaybackState(stamped)))
        let decoded = CompanionWireMessage.extractFrames(from: &wire)
        XCTAssertTrue(wire.isEmpty)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0], .command(.resyncMultiRoom))
        XCTAssertEqual(decoded[1], .macPlaybackState(stamped))

        // Backward compatibility: legacy v2.4 JSON payload without `reportedAtEpoch`
        let legacyJSON = """
        {"streamID":"\(sid.uuidString)","isPlaying":true,"position":12.5,"duration":180.0,"outputRate":48000,"isBitPerfect":false,"isDoP":false,"routeSummary":"iPad"}
        """.data(using: .utf8)!
        let legacyDecoded = try JSONDecoder().decode(CompanionMacPlaybackState.self, from: legacyJSON)
        XCTAssertNil(legacyDecoded.reportedAtEpoch)
        XCTAssertEqual(legacyDecoded.position, 12.5, accuracy: 1e-6)
    }

    func testSyncOffsetSignDirectionMatchesScheduledStartAndLiveNudge() {
        let baseEpoch = 1_700_000_100.0
        let neutral = PlaybackEngine.scheduledRenderEpoch(baseLocalEpoch: baseEpoch, userOffsetMs: 0, hardwareLatencySec: 0)
        let delayed = PlaybackEngine.scheduledRenderEpoch(baseLocalEpoch: baseEpoch, userOffsetMs: 40, hardwareLatencySec: 0)
        let earlier = PlaybackEngine.scheduledRenderEpoch(baseLocalEpoch: baseEpoch, userOffsetMs: -40, hardwareLatencySec: 0)

        XCTAssertEqual(delayed - neutral, 0.040, accuracy: 1e-6, "Positive offset (+40 ms) delays playback later")
        XCTAssertEqual(earlier - neutral, -0.040, accuracy: 1e-6, "Negative offset (-40 ms) schedules playback earlier")

        // Device with 50 ms higher hardware output latency starts rendering 48 ms earlier than 2 ms device
        let macRender = PlaybackEngine.scheduledRenderEpoch(baseLocalEpoch: baseEpoch, userOffsetMs: 0, hardwareLatencySec: 0.002)
        let ipadRender = PlaybackEngine.scheduledRenderEpoch(baseLocalEpoch: baseEpoch, userOffsetMs: 0, hardwareLatencySec: 0.050)
        XCTAssertEqual(macRender - ipadRender, 0.048, accuracy: 1e-6)
    }

    func testHeartbeatTimeoutAndStandbySettingPersistence() {
        let t0 = 1_700_000_000.0
        XCTAssertFalse(
            CompanionSyncService.isHeartbeatTimedOut(lastActivityEpoch: t0, nowEpoch: t0 + 15.0, timeoutSeconds: 30.0),
            "Activity within threshold must not time out"
        )
        XCTAssertFalse(
            CompanionSyncService.isHeartbeatTimedOut(lastActivityEpoch: t0, nowEpoch: t0 + 30.0, timeoutSeconds: 30.0),
            "Activity exactly at threshold boundary must not time out"
        )
        XCTAssertTrue(
            CompanionSyncService.isHeartbeatTimedOut(lastActivityEpoch: t0, nowEpoch: t0 + 30.5, timeoutSeconds: 30.0),
            "Activity exceeding threshold must time out"
        )
        XCTAssertFalse(
            CompanionSyncService.isHeartbeatTimedOut(lastActivityEpoch: 0, nowEpoch: t0 + 100.0, timeoutSeconds: 30.0),
            "Zero lastActivityEpoch must never report timed out"
        )
        XCTAssertFalse(
            CompanionSyncService.isHeartbeatTimedOut(lastActivityEpoch: t0, nowEpoch: t0 + 100.0, timeoutSeconds: 0),
            "Non-positive timeoutSeconds must not report timed out"
        )

        let settings = AppSettings.shared
        let defaults = UserDefaults.standard
        let key = "keepIPadReadyInBackground"
        let hadStoredValue = defaults.object(forKey: key) != nil
        let originalValue = settings.keepIPadReadyInBackground
        defer {
            settings.keepIPadReadyInBackground = originalValue
            if !hadStoredValue {
                defaults.removeObject(forKey: key)
            }
        }

        settings.keepIPadReadyInBackground = true
        XCTAssertTrue(settings.keepIPadReadyInBackground)
        XCTAssertTrue(defaults.bool(forKey: key))

        settings.keepIPadReadyInBackground = false
        XCTAssertFalse(settings.keepIPadReadyInBackground)
        XCTAssertFalse(defaults.bool(forKey: key))
    }

    func testBackgroundStandbyDesiredModeMatrixAndDisconnectSurvival() {
        // 1. Mac Catalyst -> .off even if all flags are true
        XCTAssertEqual(
            BackgroundStandbyAudio.desiredMode(
                isMac: true,
                isIPad: false,
                isIPadUserStandbyEnabled: true,
                isRemoteCastingActive: true,
                isRemoteReceivingSessionActive: true,
                isActivePlaybackRunning: false,
                isInterrupted: false
            ),
            .off
        )

        // 2. Active local playback -> .off on both iPhone and iPad
        XCTAssertEqual(
            BackgroundStandbyAudio.desiredMode(
                isMac: false,
                isIPad: false,
                isIPadUserStandbyEnabled: false,
                isRemoteCastingActive: true,
                isRemoteReceivingSessionActive: false,
                isActivePlaybackRunning: true,
                isInterrupted: false
            ),
            .off
        )
        XCTAssertEqual(
            BackgroundStandbyAudio.desiredMode(
                isMac: false,
                isIPad: true,
                isIPadUserStandbyEnabled: true,
                isRemoteCastingActive: false,
                isRemoteReceivingSessionActive: true,
                isActivePlaybackRunning: true,
                isInterrupted: false
            ),
            .off
        )

        // 3. Interrupted -> .off on both iPhone and iPad
        XCTAssertEqual(
            BackgroundStandbyAudio.desiredMode(
                isMac: false,
                isIPad: false,
                isIPadUserStandbyEnabled: false,
                isRemoteCastingActive: true,
                isRemoteReceivingSessionActive: false,
                isActivePlaybackRunning: false,
                isInterrupted: true
            ),
            .off
        )
        XCTAssertEqual(
            BackgroundStandbyAudio.desiredMode(
                isMac: false,
                isIPad: true,
                isIPadUserStandbyEnabled: true,
                isRemoteCastingActive: false,
                isRemoteReceivingSessionActive: true,
                isActivePlaybackRunning: false,
                isInterrupted: true
            ),
            .off
        )

        // 4. iPhone idle -> .off
        XCTAssertEqual(
            BackgroundStandbyAudio.desiredMode(
                isMac: false,
                isIPad: false,
                isIPadUserStandbyEnabled: true,
                isRemoteCastingActive: false,
                isRemoteReceivingSessionActive: true,
                isActivePlaybackRunning: false,
                isInterrupted: false
            ),
            .off
        )

        // 5. iPhone casting -> .remoteCastingStandby
        XCTAssertEqual(
            BackgroundStandbyAudio.desiredMode(
                isMac: false,
                isIPad: false,
                isIPadUserStandbyEnabled: false,
                isRemoteCastingActive: true,
                isRemoteReceivingSessionActive: false,
                isActivePlaybackRunning: false,
                isInterrupted: false
            ),
            .remoteCastingStandby
        )

        // 6. iPad idle with user standby OFF -> .off
        XCTAssertEqual(
            BackgroundStandbyAudio.desiredMode(
                isMac: false,
                isIPad: true,
                isIPadUserStandbyEnabled: false,
                isRemoteCastingActive: false,
                isRemoteReceivingSessionActive: false,
                isActivePlaybackRunning: false,
                isInterrupted: false
            ),
            .off
        )

        // 7. iPad idle with user standby ON -> .mixableStandby
        XCTAssertEqual(
            BackgroundStandbyAudio.desiredMode(
                isMac: false,
                isIPad: true,
                isIPadUserStandbyEnabled: true,
                isRemoteCastingActive: false,
                isRemoteReceivingSessionActive: false,
                isActivePlaybackRunning: false,
                isInterrupted: false
            ),
            .mixableStandby
        )

        // 8. iPad user standby OFF + remote receiving session active -> .mixableStandby
        XCTAssertEqual(
            BackgroundStandbyAudio.desiredMode(
                isMac: false,
                isIPad: true,
                isIPadUserStandbyEnabled: false,
                isRemoteCastingActive: false,
                isRemoteReceivingSessionActive: true,
                isActivePlaybackRunning: false,
                isInterrupted: false
            ),
            .mixableStandby
        )

        // 9. Receiver disconnect survival policy
        XCTAssertTrue(
            CompanionSyncService.shouldPreserveDirectPlaybackOnDisconnect(
                isPlayingDirectRemote: true,
                isPlaying: true,
                stopRequestedExplicitly: false
            ),
            "Active cached direct playback must survive a transient Wi-Fi disconnect"
        )
        XCTAssertFalse(
            CompanionSyncService.shouldPreserveDirectPlaybackOnDisconnect(
                isPlayingDirectRemote: true,
                isPlaying: false,
                stopRequestedExplicitly: false
            ),
            "Paused direct playback does not need disconnect preservation"
        )
        XCTAssertFalse(
            CompanionSyncService.shouldPreserveDirectPlaybackOnDisconnect(
                isPlayingDirectRemote: true,
                isPlaying: true,
                stopRequestedExplicitly: true
            ),
            "Explicit stop request must terminate direct playback immediately"
        )
        XCTAssertFalse(
            CompanionSyncService.shouldPreserveDirectPlaybackOnDisconnect(
                isPlayingDirectRemote: false,
                isPlaying: true,
                stopRequestedExplicitly: false
            ),
            "Local playback must not be treated as direct remote playback"
        )
    }

    func testTransientOutputStartErrorClassificationAndMultiRoomStatePolicy() {
        let codes = [-66681, -66665, 560_227_702, 560_947_818, 1_852_797_029, 561_015_905, -10863]
        for code in codes {
            let direct = NSError(domain: "com.apple.coreaudio.avfaudio", code: code)
            XCTAssertTrue(
                PlaybackEngine.isTransientOutputStartError(direct),
                "Expected transient classification for code \(code)"
            )
            let wrapped = NSError(
                domain: NSOSStatusErrorDomain,
                code: -1,
                userInfo: [NSUnderlyingErrorKey: direct]
            )
            XCTAssertTrue(
                PlaybackEngine.isTransientOutputStartError(wrapped),
                "Expected underlying transient classification for code \(code)"
            )
        }

        let missingFile = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)
        XCTAssertFalse(PlaybackEngine.isTransientOutputStartError(missingFile))

        XCTAssertTrue(
            CompanionSyncService.shouldApplyPeerPlaybackState(
                peerID: "mac",
                primaryPeerID: "mac",
                activePeerCount: 1,
                peerIsPlaying: false,
                otherActivePeerIsPlayingRecently: false
            ),
            "Single-receiver state updates must always apply"
        )
        XCTAssertFalse(
            CompanionSyncService.shouldApplyPeerPlaybackState(
                peerID: "mac",
                primaryPeerID: "mac",
                activePeerCount: 2,
                peerIsPlaying: false,
                otherActivePeerIsPlayingRecently: true
            ),
            "Bluetooth-paused primary peer must not pause iPhone while iPad is actively playing"
        )
        XCTAssertTrue(
            CompanionSyncService.shouldApplyPeerPlaybackState(
                peerID: "ipad",
                primaryPeerID: "mac",
                activePeerCount: 2,
                peerIsPlaying: true,
                otherActivePeerIsPlayingRecently: false
            ),
            "Secondary peer actively playing should apply live state updates"
        )
        XCTAssertTrue(
            CompanionSyncService.shouldApplyPeerPlaybackState(
                peerID: "mac",
                primaryPeerID: "mac",
                activePeerCount: 2,
                peerIsPlaying: false,
                otherActivePeerIsPlayingRecently: false
            ),
            "Primary pause applies when both receivers are paused"
        )
    }

    func testV29SyncTransportStabilityReconciliationAndThrottle() throws {
        // 1. Infrastructure Wi-Fi / USB-Ethernet transport (never channel-hopping awdl0 P2P)
        XCTAssertFalse(CompanionSyncService.usesPeerToPeerTransport)

        // 2. Transient empty Bonjour browse batches never cancel active/connecting sockets
        XCTAssertFalse(CompanionSyncService.shouldCancelConnectionOnEmptyBrowseResults(hasActiveOrConnectingSocket: true))
        XCTAssertFalse(CompanionSyncService.shouldCancelConnectionOnEmptyBrowseResults(hasActiveOrConnectingSocket: false))

        // 3. Authoritative snapshot reconciliation prevents orphaned Mac/iPad audio
        XCTAssertEqual(
            CompanionSyncService.snapshotReconciliationAction(
                isPlayingDirectRemote: true,
                isReceivingDirectStream: false,
                localTrackHash: "Album/Track.flac|art1",
                localIsPlaying: true,
                snapshotTrackHash: "Album/Track.flac|art1",
                snapshotIsDirectStream: false,
                snapshotIsPlaying: true
            ),
            .stopLocal
        )
        XCTAssertEqual(
            CompanionSyncService.snapshotReconciliationAction(
                isPlayingDirectRemote: true,
                isReceivingDirectStream: false,
                localTrackHash: "Album/Track.flac|art1",
                localIsPlaying: true,
                snapshotTrackHash: "Album/Track.flac|art1",
                snapshotIsDirectStream: true,
                snapshotIsPlaying: false
            ),
            .pauseLocal
        )
        XCTAssertEqual(
            CompanionSyncService.snapshotReconciliationAction(
                isPlayingDirectRemote: true,
                isReceivingDirectStream: false,
                localTrackHash: "Album/Track.flac|art1",
                localIsPlaying: true,
                snapshotTrackHash: "Album/Track.flac|art1",
                snapshotIsDirectStream: true,
                snapshotIsPlaying: true
            ),
            .none
        )
        XCTAssertEqual(
            CompanionSyncService.snapshotReconciliationAction(
                isPlayingDirectRemote: true,
                isReceivingDirectStream: true,
                localTrackHash: "Album/Track.flac|art1",
                localIsPlaying: true,
                snapshotTrackHash: "Album/Track.flac|art1",
                snapshotIsDirectStream: false,
                snapshotIsPlaying: false
            ),
            .none
        )

        // 4. remoteSnapshot mutation throttle eliminates 4 Hz rebuild storms
        let t0 = 1_700_000_000.0
        let baseSnap = CompanionNowPlayingSnapshot(
            deviceName: "iPhone",
            trackHash: "Album/Track.flac|art1",
            title: "Song",
            artist: "Artist",
            album: "Album",
            qualityLabel: "Hi-Res Lossless",
            formatDetail: "24-bit · 96 kHz · FLAC",
            routeSummary: "MacBook Pro Speakers · Bit-perfect",
            isPlaying: true,
            duration: 240.0,
            anchorPosition: 40.0,
            anchorTimestamp: t0,
            shuffle: false,
            repeatMode: .off,
            isDirectHiResStream: true,
            activeDirectReceiverName: "MacBook Pro",
            isBitPerfect: true
        )
        XCTAssertTrue(CompanionSyncService.shouldMutateRemoteSnapshot(previous: nil, next: baseSnap, at: t0))

        var tinyTick = baseSnap
        tinyTick.anchorPosition = 40.30
        tinyTick.anchorTimestamp = t0 + 0.25
        XCTAssertFalse(
            CompanionSyncService.shouldMutateRemoteSnapshot(previous: baseSnap, next: tinyTick, at: t0 + 0.25),
            "Smooth progress within 0.75 s must not mutate remoteSnapshot"
        )

        var routeChanged = tinyTick
        routeChanged.routeSummary = "AirPods Pro · 48 kHz"
        XCTAssertTrue(CompanionSyncService.shouldMutateRemoteSnapshot(previous: baseSnap, next: routeChanged, at: t0 + 0.25))

        var playStateChanged = tinyTick
        playStateChanged.isPlaying = false
        XCTAssertTrue(CompanionSyncService.shouldMutateRemoteSnapshot(previous: baseSnap, next: playStateChanged, at: t0 + 0.25))

        var seekJump = tinyTick
        seekJump.anchorPosition = 42.0
        XCTAssertTrue(CompanionSyncService.shouldMutateRemoteSnapshot(previous: baseSnap, next: seekJump, at: t0 + 0.25))

        var artworkArrived = tinyTick
        artworkArrived.artworkJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        XCTAssertTrue(CompanionSyncService.shouldMutateRemoteSnapshot(previous: baseSnap, next: artworkArrived, at: t0 + 0.25))

        // 5. Multi-room Bluetooth conflict triggers only when 2+ peers active and >=1 is Bluetooth
        XCTAssertFalse(CompanionSyncService.hasMultiRoomBluetoothConflict(activePeerIDs: ["mac"], bluetoothPeerIDs: ["mac"]))
        XCTAssertFalse(CompanionSyncService.hasMultiRoomBluetoothConflict(activePeerIDs: ["mac", "ipad"], bluetoothPeerIDs: []))
        XCTAssertTrue(CompanionSyncService.hasMultiRoomBluetoothConflict(activePeerIDs: ["mac", "ipad"], bluetoothPeerIDs: ["mac"]))

        // 6. Wire round-trip for peerRouteInfo + CompanionMacPlaybackState routeName/isBluetooth + legacy decode
        let sid = UUID()
        let richState = CompanionMacPlaybackState(
            streamID: sid,
            isPlaying: true,
            position: 18.5,
            duration: 210.0,
            outputRate: 48_000,
            isBitPerfect: false,
            isDoP: false,
            routeSummary: "AirPods Pro · 48 kHz",
            reportedAtEpoch: t0,
            routeName: "AirPods Pro",
            isBluetooth: true
        )
        var wire = Data()
        try wire.append(CompanionWireMessage.encodeFrame(.peerRouteInfo(routeName: "AirPods Pro", isBluetooth: true)))
        try wire.append(CompanionWireMessage.encodeFrame(.macPlaybackState(richState)))
        let decoded = CompanionWireMessage.extractFrames(from: &wire)
        XCTAssertTrue(wire.isEmpty)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0], .peerRouteInfo(routeName: "AirPods Pro", isBluetooth: true))
        XCTAssertEqual(decoded[1], .macPlaybackState(richState))

        let legacyJSON = """
        {"streamID":"\(sid.uuidString)","isPlaying":false,"position":5.0,"duration":120.0,"outputRate":96000,"isBitPerfect":true,"isDoP":false,"routeSummary":"DAC"}
        """.data(using: .utf8)!
        let legacyDecoded = try JSONDecoder().decode(CompanionMacPlaybackState.self, from: legacyJSON)
        XCTAssertNil(legacyDecoded.routeName)
        XCTAssertNil(legacyDecoded.isBluetooth)
    }
}

/// Build 27: a changed output setting restarts the song playing only when it changes how that song plays.
final class Build27PlaybackChoiceTests: XCTestCase {
    private func pcm(_ rate: Double = 44_100) -> Track {
        Track(relativePath: "b27/a.flac", fileSize: 1, modified: Date(timeIntervalSince1970: 0), duration: 60,
              sampleRate: rate, bitDepth: 16, channels: 2, formatName: "FLAC")
    }
    private func dsd() -> Track {
        Track(relativePath: "b27/a.dsf", fileSize: 1, modified: Date(timeIntervalSince1970: 0), duration: 60,
              sampleRate: 2_822_400, channels: 2, formatName: "DSF")
    }

    private func choice(_ track: Track, _ kind: OutputKind, canTryDoP: Bool = false, gain: Float = 1,
                        dsdGainDB: Double? = nil) -> PlaybackChoice {
        PlayerController.playbackChoice(for: track, settings: .shared, kind: kind, canTryDoP: canTryDoP,
                                        canUseHighRates: kind.supportsHighRates, gain: gain,
                                        dsdGainDB: track.isDSD ? (dsdGainDB ?? 0) : nil)
    }

    private func needsRestart(_ track: Track, _ kind: OutputKind, canTryDoP: Bool = false, here: Bool = true,
                              change: () -> Void) -> Bool {
        let before = choice(track, kind, canTryDoP: canTryDoP)
        change()
        return PlayerController.settingsChangeNeedsRestart(started: before, now: choice(track, kind, canTryDoP: canTryDoP),
                                                           playsOnThisDevice: here)
    }

    private func keepingSettings(_ body: () -> Void) {
        let s = AppSettings.shared
        let saved = (s.dsdMode, s.dsdPCMRate, s.dsdGainDB, s.dsdUltrasonicFilter, s.upsampleMode, s.upsampleMaxRate,
                     s.matchSampleRate, s.pureSound)
        defer {
            (s.dsdMode, s.dsdPCMRate, s.dsdGainDB, s.dsdUltrasonicFilter, s.upsampleMode, s.upsampleMaxRate,
             s.matchSampleRate, s.pureSound) = saved
        }
        // Pure Sound sets aside upsampling and rate matching, and the app keeps it between runs.
        s.pureSound = false
        body()
    }

    func testDSDOptionsRestartOnlyADSDSong() {
        keepingSettings {
            let s = AppSettings.shared
            s.dsdPCMRate = 176_400
            s.dsdUltrasonicFilter = false
            XCTAssertFalse(needsRestart(pcm(), .usbDAC) { s.dsdPCMRate = 352_800 })
            XCTAssertTrue(needsRestart(dsd(), .usbDAC) { s.dsdPCMRate = 88_200 })
            XCTAssertFalse(needsRestart(pcm(), .usbDAC) { s.dsdUltrasonicFilter = true })
            XCTAssertTrue(needsRestart(dsd(), .usbDAC) { s.dsdUltrasonicFilter = false })
            s.dsdMode = .pcm
            XCTAssertTrue(needsRestart(dsd(), .usbDAC, canTryDoP: true) { s.dsdMode = .dop })
            // DoP can't be used on this output: nothing changes for the song.
            XCTAssertFalse(needsRestart(dsd(), .speaker, canTryDoP: false) { s.dsdMode = .pcm })
            XCTAssertFalse(needsRestart(pcm(), .usbDAC, canTryDoP: true) { s.dsdMode = .dop })
        }
    }

    func testDSDGainRestartsADSDSongOnly() {
        let before = choice(dsd(), .usbDAC, dsdGainDB: 0)
        XCTAssertTrue(PlayerController.settingsChangeNeedsRestart(started: before, now: choice(dsd(), .usbDAC, dsdGainDB: 6),
                                                                  playsOnThisDevice: true))
        XCTAssertFalse(PlayerController.settingsChangeNeedsRestart(started: before, now: choice(dsd(), .usbDAC, dsdGainDB: 0),
                                                                   playsOnThisDevice: true))
    }

    func testUpsamplingRestartsOnlyPCMOnAnOutputThatUsesIt() {
        keepingSettings {
            let s = AppSettings.shared
            s.upsampleMode = .off
            s.upsampleMaxRate = 384_000
            XCTAssertTrue(needsRestart(pcm(), .usbDAC) { s.upsampleMode = .x4 })
            XCTAssertTrue(needsRestart(pcm(), .usbDAC) { s.upsampleMaxRate = 96_000; s.upsampleMode = .max })
            XCTAssertFalse(needsRestart(dsd(), .usbDAC) { s.upsampleMode = .x2 })
            // A transmitter always gets the file's own rate.
            XCTAssertFalse(needsRestart(pcm(), .bluetoothTransmitter) { s.upsampleMode = .x4 })
        }
    }

    func testReplayGainAndHeadroomRestartOnlyWhenTheLevelChanges() {
        let before = choice(pcm(), .bluetooth, gain: 1)
        XCTAssertFalse(PlayerController.settingsChangeNeedsRestart(started: before, now: choice(pcm(), .bluetooth, gain: 1),
                                                                   playsOnThisDevice: true))
        XCTAssertTrue(PlayerController.settingsChangeNeedsRestart(started: before, now: choice(pcm(), .bluetooth, gain: 0.89),
                                                                  playsOnThisDevice: true))
        // Rounding noise in the level is not a change.
        XCTAssertFalse(PlayerController.settingsChangeNeedsRestart(started: before, now: choice(pcm(), .bluetooth, gain: 1.000_01),
                                                                   playsOnThisDevice: true))
    }

    func testHeadroomOnlyCountsOnLossyWireless() {
        let s = AppSettings.shared
        let saved = (s.wirelessHeadroom, s.replayGainMode)
        defer { (s.wirelessHeadroom, s.replayGainMode) = saved }
        s.replayGainMode = .off
        let player = PlayerController(settings: s)
        s.wirelessHeadroom = true
        let wiredOn = player.wirelessHeadroom(for: pcm(), replayGain: 1, kind: .usbDAC).gain
        let btOn = player.wirelessHeadroom(for: pcm(), replayGain: 1, kind: .bluetooth).gain
        s.wirelessHeadroom = false
        XCTAssertEqual(wiredOn, player.wirelessHeadroom(for: pcm(), replayGain: 1, kind: .usbDAC).gain)
        XCTAssertNotEqual(btOn, player.wirelessHeadroom(for: pcm(), replayGain: 1, kind: .bluetooth).gain)
    }

    func testOnlyThisDevicesOwnOutputRestarts() {
        keepingSettings {
            let s = AppSettings.shared
            s.upsampleMode = .off
            XCTAssertFalse(needsRestart(pcm(), .usbDAC, here: false) { s.upsampleMode = .x4 })
            XCTAssertFalse(PlayerController.settingsChangeNeedsRestart(started: nil, now: choice(pcm(), .usbDAC),
                                                                       playsOnThisDevice: true))
        }
    }

    func testMatchSampleRateRestarts() {
        keepingSettings {
            let s = AppSettings.shared
            s.matchSampleRate = true
            XCTAssertTrue(needsRestart(pcm(), .usbDAC) { s.matchSampleRate = false })
        }
    }
}

/// Build 27: the extra re-activation for a USB DAC's clock switch is remembered only when it was needed.
final class Build27RateRetryTests: XCTestCase {
    func testASwitchThatWorkedIsNotRemembered() {
        var memory = RateRetryMemory()
        XCTAssertFalse(memory.shouldRetry(route: "dac", rate: 96_000, switched: true))
        // The same rate later fails to switch: it still gets its one retry.
        XCTAssertTrue(memory.shouldRetry(route: "dac", rate: 96_000, switched: false))
        XCTAssertFalse(memory.shouldRetry(route: "dac", rate: 96_000, switched: false), "only once")
        XCTAssertTrue(memory.shouldRetry(route: "dac", rate: 192_000, switched: false), "another rate is its own try")
    }

    func testPluggingInAgainAllowsTheRetryAgain() {
        var memory = RateRetryMemory()
        XCTAssertTrue(memory.shouldRetry(route: "dac", rate: 96_000, switched: false))
        memory.forget()
        XCTAssertTrue(memory.shouldRetry(route: "dac", rate: 96_000, switched: false))
    }
}

/// Build 27: Reset to Recommended Defaults and backups.
final class Build27SettingsResetTests: XCTestCase {
    func testResetClearsThePickedProfileAndTransmitterAnswersButKeepsProfiles() {
        let s = AppSettings.shared
        let saved = s.backupValues()
        let savedProfiles = s.eqProfiles
        let savedID = s.eqProfileID, savedOverrides = s.transmitterOverrides
        defer {
            s.apply(backup: saved)
            s.eqProfiles = savedProfiles
            s.eqProfileID = savedID
            s.transmitterOverrides = savedOverrides
        }
        let profile = EQProfile(name: "xctest-b27", preamp: 0, filters: [])
        s.eqProfiles.append(profile)
        s.eqProfileID = profile.id
        s.transmitterOverrides = ["xctest-dac": true]
        s.resetToRecommendedDefaults()
        XCTAssertNil(s.eqProfileID)
        XCTAssertTrue(s.transmitterOverrides.isEmpty)
        XCTAssertTrue(s.eqProfiles.contains { $0.id == profile.id }, "the profiles themselves stay")
    }

    // Lock Screen Controls While Sending: off by default, carried by backups, off again after a reset.
    func testLockScreenWhileSendingDefaultBackupAndReset() {
        let s = AppSettings.shared
        let d = UserDefaults.standard
        let key = "lockScreenControlsWhileSending"
        let saved = s.lockScreenControlsWhileSending
        let hadStoredValue = d.object(forKey: key) != nil
        // The reset below changes every setting (Pure Sound, sample rate, EQ…): put them all back.
        let savedValues = s.backupValues()
        let savedProfiles = s.eqProfiles
        let savedID = s.eqProfileID, savedOverrides = s.transmitterOverrides
        defer {
            s.apply(backup: savedValues)
            s.eqProfiles = savedProfiles
            s.eqProfileID = savedID
            s.transmitterOverrides = savedOverrides
            s.lockScreenControlsWhileSending = saved
            if !hadStoredValue { d.removeObject(forKey: key) }
        }
        d.removeObject(forKey: key)
        XCTAssertFalse(d.bool(forKey: key), "registered default is off")

        s.lockScreenControlsWhileSending = true
        let values = s.backupValues()
        XCTAssertEqual(values[key] as? Bool, true)
        s.lockScreenControlsWhileSending = false
        s.apply(backup: values)
        XCTAssertTrue(s.lockScreenControlsWhileSending)

        s.resetToRecommendedDefaults()
        XCTAssertFalse(s.lockScreenControlsWhileSending)
        XCTAssertFalse(d.bool(forKey: key))
    }

    // Off keeps today's mixable keep-alive (no Lock Screen player, AirPods stay); on is not mixable.
    func testCastingKeepAliveOptionsForLockScreenSetting() {
        XCTAssertEqual(AudioSessionManager.remoteCastingKeepAliveOptions(showsLockScreen: false), [.mixWithOthers])
        XCTAssertEqual(AudioSessionManager.remoteCastingKeepAliveOptions(showsLockScreen: true), [])
    }

    func testBackupCarriesShowInSpotlight() {
        let s = AppSettings.shared
        let saved = s.showInSpotlight
        defer { s.showInSpotlight = saved }
        s.showInSpotlight = false
        let values = s.backupValues()
        XCTAssertEqual(values["showInSpotlight"] as? Bool, false)
        s.showInSpotlight = true
        s.apply(backup: values)
        XCTAssertFalse(s.showInSpotlight)
    }
}

/// Build 27: the bit-perfect banner shows when the output or its bit-perfect state changes, not for every song.
final class Build27BannerTests: XCTestCase {
    private func status(_ route: String, bitPerfect: Bool = false, dop: Bool = false, rate: Double = 44_100) -> OutputStatus {
        var s = OutputStatus()
        s.routeName = route
        s.outputRate = rate
        s.nativeRate = rate
        s.isDoP = dop
        // Everything off is bit-perfect; a resample makes it not.
        if !bitPerfect && !dop { s.resampledByApp = true }
        return s
    }

    func testOnlyAChangeAnnounces() {
        typealias B = PlayerController.BannerState
        let dac = B(status("DAC", bitPerfect: true))
        XCTAssertTrue(PlayerController.bannerAnnounces(previous: nil, now: dac))
        XCTAssertFalse(PlayerController.bannerAnnounces(previous: dac, now: B(status("DAC", bitPerfect: true, rate: 96_000))),
                       "the next song at another rate: no banner")
        XCTAssertTrue(PlayerController.bannerAnnounces(previous: dac, now: B(status("DAC", dop: true))), "DoP now")
        XCTAssertTrue(PlayerController.bannerAnnounces(previous: dac, now: B(status("Other DAC", bitPerfect: true))))
        let notBP = B(status("DAC"))
        XCTAssertFalse(PlayerController.bannerAnnounces(previous: dac, now: notBP), "nothing to announce")
        XCTAssertTrue(PlayerController.bannerAnnounces(previous: notBP, now: dac), "bit-perfect again")
    }
}

/// Build 30: Pure Sound pauses the app's own sound changes and gives every setting back.
final class Build30PureSoundTests: XCTestCase {
    private func song(_ rate: Double = 44_100) -> Track {
        Track(relativePath: "b30/a.flac", fileSize: 1, modified: Date(timeIntervalSince1970: 0), duration: 60,
              sampleRate: rate, bitDepth: 16, channels: 2, formatName: "FLAC")
    }

    private func choice(_ track: Track, _ kind: OutputKind) -> PlaybackChoice {
        PlayerController.playbackChoice(for: track, settings: .shared, kind: kind, canTryDoP: false,
                                        canUseHighRates: kind.supportsHighRates, gain: 1, dsdGainDB: nil)
    }

    private func withOwnSound(_ body: (AppSettings) -> Void) {
        let s = AppSettings.shared
        let values = s.backupValues()
        let profiles = s.eqProfiles
        defer {
            s.eqProfiles = profiles
            s.apply(backup: values)
            s.pureSound = values["pureSound"] as? Bool ?? false
        }
        s.pureSound = false
        s.eqEnabled = true
        s.eqMode = .graphic
        s.selectEQPreset(named: "Bass Boost")
        s.adaptiveLoudness = true
        s.replayGainMode = .album
        s.upsampleMode = .x4
        s.matchSampleRate = false
        body(s)
    }

    func testPureSoundPausesEverythingAndGivesItBack() {
        withOwnSound { s in
            let own = s.processing(forOutputUID: "x", outputKind: .wiredHeadphones, outputVolume: 0.3)
            XCTAssertFalse(own.eqFilters.isEmpty)
            XCTAssertNotEqual(own.loudnessContour, .off)

            s.pureSound = true
            let pure = s.processing(forOutputUID: "x", outputKind: .wiredHeadphones, outputVolume: 0.3)
            XCTAssertTrue(pure.eqFilters.isEmpty)
            XCTAssertEqual(pure.eqPreampDB, 0)
            XCTAssertEqual(pure.loudnessContour, .off)
            XCTAssertEqual(pure.replayGainMode, .off)
            XCTAssertEqual(s.activeUpsampleMode, .off)
            XCTAssertTrue(s.activeMatchSampleRate)
            XCTAssertFalse(s.activeEQEnabled)

            // Nothing of the listener's own was changed.
            XCTAssertTrue(s.eqEnabled)
            XCTAssertEqual(s.eqPresetName, "Bass Boost")
            XCTAssertTrue(s.adaptiveLoudness)
            XCTAssertEqual(s.replayGainMode, .album)
            XCTAssertEqual(s.upsampleMode, .x4)
            XCTAssertFalse(s.matchSampleRate)

            s.pureSound = false
            let back = s.processing(forOutputUID: "x", outputKind: .wiredHeadphones, outputVolume: 0.3)
            XCTAssertEqual(back.eqFilters, own.eqFilters)
            XCTAssertEqual(back.eqPreampDB, own.eqPreampDB)
            XCTAssertEqual(back.loudnessContour, own.loudnessContour)
            XCTAssertEqual(back.replayGainMode, .album)
        }
    }

    /// A headphone profile tied to the output is paused too.
    func testPureSoundPausesAProfileTiedToTheOutput() {
        withOwnSound { s in
            var profile = EQProfile(name: "xctest-b30", preamp: -3,
                                    filters: [EQFilter(kind: .peak, frequency: 100, gain: 3, q: 1)])
            profile.outputs = [EQProfile.Output(uid: "b30-out", name: "Out")]
            s.eqProfiles.append(profile)
            XCTAssertEqual(s.activeEQ(forOutputUID: "b30-out").name, "xctest-b30")
            s.pureSound = true
            XCTAssertTrue(s.activeEQ(forOutputUID: "b30-out").filters.isEmpty)
            XCTAssertFalse(s.activeEQ(forOutputUID: "b30-out").isOutputProfile)
            s.pureSound = false
            XCTAssertEqual(s.activeEQ(forOutputUID: "b30-out").name, "xctest-b30")
        }
    }

    func testPureSoundRestartsOnlyWhenTheSongWasConverted() {
        withOwnSound { s in
            func restarts() -> Bool {
                s.pureSound = false
                let before = choice(song(), .usbDAC)
                s.pureSound = true
                return PlayerController.settingsChangeNeedsRestart(started: before, now: choice(song(), .usbDAC),
                                                                   playsOnThisDevice: true)
            }
            XCTAssertTrue(restarts(), "4x upsampling was on")
            s.upsampleMode = .off
            s.matchSampleRate = true
            XCTAssertFalse(restarts(), "only the Equalizer and loudness change, which work live")
        }
    }

    func testPureSoundIsBackedUpAndResetTurnsItOff() {
        withOwnSound { s in
            let profileID = s.eqProfileID
            let overrides = s.transmitterOverrides
            s.pureSound = true
            let values = s.backupValues()
            XCTAssertEqual(values["pureSound"] as? Bool, true)
            s.pureSound = false
            s.apply(backup: values)
            XCTAssertTrue(s.pureSound)
            s.resetToRecommendedDefaults()
            XCTAssertFalse(s.pureSound)
            s.eqProfileID = profileID
            s.transmitterOverrides = overrides
        }
    }

    func testLevelRisesSoftlyAndNeverAboveNormal() {
        typealias P = PlayerController
        XCTAssertEqual(P.levelRise(fromDB: -6, at: 0, wait: 0.8), 0.501, accuracy: 0.001)
        XCTAssertEqual(P.levelRise(fromDB: -6, at: 0.8, wait: 0.8), 0.501, accuracy: 0.001)
        XCTAssertEqual(P.levelRise(fromDB: -6, at: 1.55, wait: 0.8), 0.708, accuracy: 0.001)
        XCTAssertEqual(P.levelRise(fromDB: -6, at: 2.4, wait: 0.8), 1)
        XCTAssertEqual(P.levelRise(fromDB: 4, at: 0, wait: 0), 1, "never louder than normal")
    }

    /// An output fixed at 48 kHz: the app converts a 44.1 kHz song to it. That is "Converted", not "Upsampled",
    /// unless the app itself asked for the higher rate.
    func testRateConversionIsUpsampledOnlyWhenTheAppAskedForIt() {
        var s = OutputStatus()
        s.nativeRate = 44_100
        s.outputRate = 48_000
        s.resampledByApp = true
        let rates = "\(Track.rateString(44_100)) → \(Track.rateString(48_000))"
        XCTAssertEqual(s.summary, "Converted " + rates)
        XCTAssertEqual(s.detailLines.first { $0.0 == "Rate conversion" }?.1,
                       "Mastering-quality (output can't run at source rate)")
        s.upsampleRequested = true
        XCTAssertEqual(s.summary, "Upsampled " + rates)
        XCTAssertEqual(s.detailLines.first { $0.0 == "Rate conversion" }?.1, "Upsampled, Mastering-quality converter")
    }

    /// The Mac's own speakers and headphone jack: macOS sets the level after the app. A USB DAC does it itself.
    func testMacVolumeCountsOnlyForBuiltInOutput() {
        typealias A = AudioSessionManager
        XCTAssertTrue(A.macVolumeChangesSamples(builtIn: true, volume: 0.5))
        XCTAssertFalse(A.macVolumeChangesSamples(builtIn: true, volume: 1))
        XCTAssertFalse(A.macVolumeChangesSamples(builtIn: true, volume: nil))
        XCTAssertFalse(A.macVolumeChangesSamples(builtIn: false, volume: 0.5))
    }
}

// MARK: - Build 31

/// Pure Sound switched during the soft level rise: the rise ends at full level, but only after the engine has
/// the change (the new settings, the pause, the next song), never before it.
@MainActor
final class Build31PureSoundRiseTests: XCTestCase {
    private var player: PlayerController?
    private var files: [URL] = []
    private var savedValues: [String: Any] = [:]
    private var savedProfiles: [EQProfile] = []
    private var savedProfileID: UUID?
    private var savedOverrides: [String: Bool] = [:]

    override func setUp() async throws {
        let s = AppSettings.shared
        savedValues = s.backupValues()
        savedProfiles = s.eqProfiles
        savedProfileID = s.eqProfileID
        savedOverrides = s.transmitterOverrides
    }

    override func tearDown() async throws {
        if let player, player.isPlaying { player.pause() }
        player = nil
        let s = AppSettings.shared
        s.eqProfiles = savedProfiles
        s.apply(backup: savedValues)
        s.pureSound = savedValues["pureSound"] as? Bool ?? false
        s.eqProfileID = savedProfileID
        s.transmitterOverrides = savedOverrides
        for f in files { try? FileManager.default.removeItem(at: f) }
        try await Task.sleep(for: .milliseconds(200))
    }

    /// A silent 16-bit stereo 44.1 kHz WAV in the library folder.
    private func song(_ title: String, seconds: Double = 30) throws -> Track {
        let rate = 44_100, frames = Int(Double(rate) * seconds), block = 4
        var d = Data()
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + frames * block)
        d.append(contentsOf: Array("WAVE".utf8)); d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1); u16(2); u32(rate); u32(rate * block); u16(block); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(frames * block)
        d.append(Data(count: frames * block))
        let rel = "__b31_test__/\(title)_\(UUID().uuidString.prefix(6)).wav"
        let url = LibraryStore.musicRoot.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try d.write(to: url)
        files.append(url)
        return Track(relativePath: rel, fileSize: Int64(d.count), modified: Date(), title: title, artist: "Test",
                     duration: seconds, sampleRate: Double(rate), bitDepth: 16, channels: 2, formatName: "WAV")
    }

    private func waitUntil(_ seconds: Double, _ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { XCTFail("Timed out: \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Plays, switches Pure Sound on (the Equalizer's negative pre-amp goes, so the level rises softly) and
    /// waits until the rise is half way.
    private func playAndStartRise(upsample: Bool) async throws -> PlayerController {
        let s = AppSettings.shared
        s.pureSound = false
        s.eqEnabled = true
        s.eqMode = .graphic
        s.selectEQPreset(named: "Bass Boost")
        s.adaptiveLoudness = true
        s.replayGainMode = .off
        s.upsampleMode = upsample ? .x4 : .off
        s.matchSampleRate = !upsample
        let p = PlayerController(settings: s)
        player = p
        p.play([try song("One"), try song("Two")])
        try await waitUntil(5, "playing") { p.isPlaying }
        try await Task.sleep(for: .milliseconds(500))
        p.engineForTests.setCallLogging(true)
        p.setPureSound(true)
        XCTAssertTrue(p.isLevelRiseActive, "set up: the level rises softly")
        try await Task.sleep(for: .milliseconds(upsample ? 1_300 : 700))
        XCTAssertTrue(p.isLevelRiseActive, "set up: still rising")
        XCTAssertLessThan(p.engineForTests.currentFadeVolume, 0.999, "set up: below full level")
        return p
    }

    /// The engine calls made from now on.
    private func calls(after count: Int, of p: PlayerController) -> [String] {
        Array(p.engineForTests.loggedCalls().dropFirst(count))
    }

    private func assertFullLevelOnlyAfter(_ step: String, in log: [String], file: StaticString = #filePath, line: UInt = #line) {
        guard let full = log.firstIndex(of: "fade 1.00") else { return XCTFail("never back to full level: \(log)", file: file, line: line) }
        guard let change = log.firstIndex(of: step) else { return XCTFail("no \(step): \(log)", file: file, line: line) }
        XCTAssertLessThan(change, full, "\(step) first, then the full level: \(log)", file: file, line: line)
    }

    func testPureSoundOffMidRiseEndsAfterTheSettingsReachedTheEngine() async throws {
        let p = try await playAndStartRise(upsample: false)
        let n = p.engineForTests.loggedCalls().count
        p.setPureSound(false)
        let log = calls(after: n, of: p)
        assertFullLevelOnlyAfter("processing", in: log)
        XCTAssertFalse(p.isLevelRiseActive, "no rise left running")
        try await Task.sleep(for: .milliseconds(2_000))
        XCTAssertEqual(p.engineForTests.currentFadeVolume, 1, accuracy: 0.0001, "the sound is not left too quiet")
    }

    func testPureSoundOffMidRiseWithARestartEndsAfterTheRestart() async throws {
        let p = try await playAndStartRise(upsample: true)
        let n = p.engineForTests.loggedCalls().count
        p.setPureSound(false)
        XCTAssertTrue(p.isLevelRiseActive, "held until the song restarts")
        try await waitUntil(5, "restarted at full level") { !p.isLevelRiseActive }
        let log = calls(after: n, of: p)
        assertFullLevelOnlyAfter("start", in: log)
        XCTAssertEqual(p.engineForTests.currentFadeVolume, 1, accuracy: 0.0001)
    }

    func testPauseMidRisePausesFirstThenFullLevel() async throws {
        let p = try await playAndStartRise(upsample: false)
        let n = p.engineForTests.loggedCalls().count
        p.pause()
        assertFullLevelOnlyAfter("pause", in: calls(after: n, of: p))
        XCTAssertFalse(p.isLevelRiseActive)
        try await Task.sleep(for: .milliseconds(2_000))
        XCTAssertEqual(p.engineForTests.currentFadeVolume, 1, accuracy: 0.0001, "a resume is not too quiet")
    }

    func testNextSongMidRiseStartsAtItsOwnFullLevel() async throws {
        let p = try await playAndStartRise(upsample: false)
        let n = p.engineForTests.loggedCalls().count
        p.next()
        assertFullLevelOnlyAfter("start", in: calls(after: n, of: p))
        XCTAssertFalse(p.isLevelRiseActive)
        try await waitUntil(5, "Two plays") { p.current?.track.title == "Two" && p.isPlaying }
        try await Task.sleep(for: .milliseconds(2_000))
        XCTAssertEqual(p.engineForTests.currentFadeVolume, 1, accuracy: 0.0001, "no old rise touches the new song")
    }
}

/// Wi-Fi Transfer: after 3 wrong codes in a row each answer waits at least 2 s, without sleeping on the
/// server's queue; the right code still works, and 10 wrong codes still make a new one.
final class Build31WiFiCodeTests: XCTestCase {
    func testGateSpacingAndNewCode() {
        var g = WiFiCodeGate()
        let t: UInt64 = 1_000_000_000_000
        for _ in 0..<3 {
            XCTAssertEqual(g.schedule(nowNanos: t), t, "the first 3 are answered at once")
            XCTAssertFalse(g.record(right: false, wasScheduled: false))
        }
        let a = g.schedule(nowNanos: t)!
        XCTAssertEqual(a, t + WiFiCodeGate.delayNanos)
        let b = g.schedule(nowNanos: t)!
        XCTAssertEqual(b, a + WiFiCodeGate.delayNanos, "one at a time, 2 s apart")
        _ = g.schedule(nowNanos: t)
        _ = g.schedule(nowNanos: t)
        XCTAssertNil(g.schedule(nowNanos: t), "too many waiting")
        for _ in 0..<4 { XCTAssertFalse(g.record(right: false, wasScheduled: true)) }
        XCTAssertEqual(g.waiting, 0)
        // 3 + 4 = 7 wrong; the 10th makes a new code.
        _ = g.record(right: false, wasScheduled: false)
        _ = g.record(right: false, wasScheduled: false)
        XCTAssertTrue(g.record(right: false, wasScheduled: false), "new code after 10 wrong")
        XCTAssertEqual(g.wrongInARow, 10, "the slow answers go on with the new code")
        XCTAssertGreaterThan(g.schedule(nowNanos: t + 100 * WiFiCodeGate.delayNanos)!, t + 100 * WiFiCodeGate.delayNanos)
        XCTAssertFalse(g.record(right: true, wasScheduled: true))
        XCTAssertEqual(g.wrongInARow, 0)
        XCTAssertEqual(g.schedule(nowNanos: t), t, "the right code makes it quick again")
    }

    private func check(_ server: WiFiTransferServer, _ code: String?) -> (Bool?, Double) {
        let done = expectation(description: "answer")
        let began = Date()
        let box = AnswerBox()
        server.checkCodeForTests(code) { answer in
            box.set(answer)
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        return (box.value, Date().timeIntervalSince(began))
    }

    func testServerWaitsAfterThreeWrongCodesWithoutBlockingItsQueue() {
        let server = WiFiTransferServer()
        server.setCodeForTests("1234")
        for _ in 0..<3 {
            let (right, seconds) = check(server, "0000")
            XCTAssertEqual(right, false)
            XCTAssertLessThan(seconds, 0.5)
        }
        // The 4th is answered after 2 s; meanwhile the queue still answers other work at once.
        let done = expectation(description: "4th")
        let began = Date()
        let box = AnswerBox()
        server.checkCodeForTests("0000") { box.set($0); done.fulfill() }
        Thread.sleep(forTimeInterval: 0.2)
        let queueFree = Date()
        XCTAssertEqual(server.activeCodeForTests, "1234")
        XCTAssertLessThan(Date().timeIntervalSince(queueFree), 0.2, "no sleeping on the server's queue")
        wait(for: [done], timeout: 5)
        XCTAssertEqual(box.value, false)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(began), 1.95)

        let (right, seconds) = check(server, "1234")
        XCTAssertEqual(right, true, "the right code still works")
        XCTAssertGreaterThanOrEqual(seconds, 1.95, "slowly too")
        let (_, after) = check(server, "0000")
        XCTAssertLessThan(after, 0.5, "quick again after the right code")
    }

    func testTenWrongCodesMakeANewCodeThatWorks() {
        let server = WiFiTransferServer()
        server.setCodeForTests("1234")
        for _ in 0..<10 { XCTAssertEqual(check(server, "0000").0, false) }
        let fresh = server.activeCodeForTests
        XCTAssertEqual(fresh.count, 4)
        if fresh != "1234" { XCTAssertEqual(check(server, "1234").0, false, "the old code is gone") }
        XCTAssertEqual(check(server, fresh).0, true)
    }
}

private final class AnswerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool??
    var value: Bool? { lock.withLock { stored ?? nil } }
    func set(_ v: Bool?) { lock.withLock { stored = .some(v) } }
}
