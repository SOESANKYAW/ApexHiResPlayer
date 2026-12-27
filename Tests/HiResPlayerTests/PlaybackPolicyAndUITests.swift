import UIKit
import XCTest
@testable import HiResPlayer

final class PlaybackPolicyAndUITests: XCTestCase {
    func testAutoEqParserValidMinimalAndInvalidInputs() throws {
        let fullText = """
        Preamp: -6.0 dB
        Filter 1: ON PK Fc 100 Hz Gain 3.0 dB Q 1.00
        Filter 2: ON PK Fc 1000 Hz Gain -3.0 dB Q 2.00
        Filter 3: ON PK Fc 10000 Hz Gain 6.0 dB Q 4.00
        """
        let fullParsed = try AutoEqParser.parse(fullText)
        XCTAssertEqual(fullParsed.filters.count, 3)
        XCTAssertEqual(fullParsed.preamp, -6.0)
        XCTAssertEqual(fullParsed.skipped, 0)
        XCTAssertEqual(fullParsed.dropped, 0)

        let minimalParsed = try AutoEqParser.parse("filter on pk fc 10000 gain 6 q 4")
        XCTAssertEqual(minimalParsed.filters.count, 1)
        XCTAssertEqual(minimalParsed.filters[0].frequency, 10_000, accuracy: 0.1)
        XCTAssertEqual(minimalParsed.filters[0].gain, 6.0, accuracy: 0.01)
        XCTAssertEqual(minimalParsed.filters[0].q, 4.0, accuracy: 0.01)

        XCTAssertThrowsError(try AutoEqParser.parse("not an eq profile")) { error in
            XCTAssertEqual(error as? AutoEqParser.ParseError, .noFilters)
        }
    }

    func testWirelessHeadroomDecisionsAndUSBExemption() {
        let settings = AppSettings.shared
        let prevHeadroom = settings.wirelessHeadroom
        let prevRG = settings.replayGainMode
        defer {
            settings.wirelessHeadroom = prevHeadroom
            settings.replayGainMode = prevRG
        }

        settings.wirelessHeadroom = true
        settings.replayGainMode = .off
        let controller = PlayerController(settings: settings)

        var quiet = Track(
            relativePath: "__xctest_unique_quiet__/01.flac",
            fileSize: 100,
            modified: Date(),
            duration: 10,
            sampleRate: 44_100,
            channels: 2,
            formatName: "FLAC"
        )
        quiet.rgTrackPeak = 0.50
        let hQuiet = controller.wirelessHeadroom(for: quiet, replayGain: 1.0, kind: .bluetooth)
        XCTAssertEqual(hQuiet.gain, 1.0, accuracy: 1e-6)
        XCTAssertFalse(hQuiet.estimated)

        var hot = Track(
            relativePath: "__xctest_unique_hot__/02.flac",
            fileSize: 100,
            modified: Date(),
            duration: 10,
            sampleRate: 44_100,
            channels: 2,
            formatName: "FLAC"
        )
        hot.rgTrackPeak = 1.15
        let hHot = controller.wirelessHeadroom(for: hot, replayGain: 1.0, kind: .bluetooth)
        XCTAssertEqual(hHot.gain, Float(0.891_251 / 1.15), accuracy: 1e-5)
        XCTAssertFalse(hHot.estimated)

        let unknown = Track(
            relativePath: "__xctest_unique_unknown_\(UUID().uuidString)__/03.flac",
            fileSize: 100,
            modified: Date(),
            duration: 10,
            sampleRate: 44_100,
            channels: 2,
            formatName: "FLAC"
        )
        let hUnknown = controller.wirelessHeadroom(for: unknown, replayGain: 1.0, kind: .bluetooth)
        XCTAssertEqual(hUnknown.gain, 0.891_251, accuracy: 1e-5)
        XCTAssertTrue(hUnknown.estimated)

        let hDAC = controller.wirelessHeadroom(for: hot, replayGain: 1.0, kind: .usbDAC)
        XCTAssertEqual(hDAC.gain, 1.0, accuracy: 1e-6)
        XCTAssertFalse(hDAC.estimated)
    }

    func testOutputStatusSignalPathHeadroomAndBitPerfectRules() {
        var btZero = OutputStatus()
        btZero.outputRate = 48_000
        btZero.nativeRate = 44_100
        btZero.isBluetooth = true
        btZero.outputKind = .bluetooth
        btZero.headroomDB = 0
        btZero.headroomEnabled = true
        btZero.headroomEstimated = false
        let zeroRow = btZero.detailLines.first { $0.0 == "Wireless headroom" }?.1
        XCTAssertEqual(zeroRow, "0.0 dB needed (from true peak; below -1 dBFS)")

        var btEst = btZero
        btEst.headroomDB = -1.0
        btEst.headroomEstimated = true
        let estRow = btEst.detailLines.first { $0.0 == "Wireless headroom" }?.1
        XCTAssertEqual(estRow, "-1.0 dB before the Bluetooth codec (estimated; measuring true peak)")

        var btOff = btZero
        btOff.headroomEnabled = false
        let offRow = btOff.detailLines.first { $0.0 == "Wireless headroom" }?.1
        XCTAssertEqual(offRow, "Off")

        var dac = OutputStatus()
        dac.nativeRate = 96_000
        dac.outputRate = 96_000
        dac.isUSB = true
        dac.outputKind = .usbDAC
        XCTAssertTrue(dac.isBitPerfect)
        XCTAssertNil(dac.detailLines.first { $0.0 == "Wireless headroom" })

        var downmixed = dac
        downmixed.downmixedFromChannels = 7
        XCTAssertFalse(downmixed.isBitPerfect)

        var contoured = dac
        contoured.loudnessActive = true
        XCTAssertFalse(contoured.isBitPerfect)
    }
}
