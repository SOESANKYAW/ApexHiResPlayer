import XCTest
import UIKit
@testable import HiResPlayer

final class SettingsSearchTests: XCTestCase {
    typealias ID = SettingsSearch.ID

    func testEmptyQueryMatchesEverything() {
        XCTAssertFalse(SettingsSearch.isActive(""))
        XCTAssertFalse(SettingsSearch.isActive("   - "))
        XCTAssertEqual(SettingsSearch.matchingIDs(query: ""), SettingsSearch.allIDs)
    }

    func testIdsAreUnique() {
        XCTAssertEqual(SettingsSearch.allIDs.count, SettingsSearch.entries.count)
    }

    func testCaseAndDiacriticInsensitive() {
        XCTAssertTrue(SettingsSearch.matches(id: ID.equalizer, query: "ÉQUALIZER"))
        XCTAssertTrue(SettingsSearch.matches(id: ID.replayGain, query: "replaygaín"))
        XCTAssertTrue(SettingsSearch.matches(id: ID.onlineLyrics, query: "LRC"))
    }

    func testSynonymsFindTheRightRows() {
        XCTAssertTrue(SettingsSearch.matches(id: ID.matchSampleRate, query: "dac"))
        XCTAssertTrue(SettingsSearch.matches(id: ID.dsdPlayback, query: "dop"))
        XCTAssertTrue(SettingsSearch.matches(id: ID.dsdPlayback, query: "SACD"))
        XCTAssertTrue(SettingsSearch.matches(id: ID.wirelessHeadroom, query: "airpods"))
        XCTAssertTrue(SettingsSearch.matches(id: ID.adaptiveLoudness, query: "low volume"))
        XCTAssertTrue(SettingsSearch.matches(id: ID.replayGain, query: "normalize"))
        XCTAssertTrue(SettingsSearch.matches(id: ID.onlineLyrics, query: "zawgyi"))
        XCTAssertTrue(SettingsSearch.matches(id: ID.hogMode, query: "exclusive"))
        XCTAssertTrue(SettingsSearch.matches(id: ID.wifiTransfer, query: "upload"))
        XCTAssertTrue(SettingsSearch.matches(id: ID.wifiTransfer, query: "wifi"))
        XCTAssertFalse(SettingsSearch.matches(id: ID.matchSampleRate, query: "dop"))
    }

    func testWholeWordOrPrefixOnly() {
        // Prefix of a word matches.
        XCTAssertTrue(SettingsSearch.matches(id: ID.matchSampleRate, query: "samp"))
        // Text inside a word (not a prefix) does not.
        XCTAssertFalse(SettingsSearch.matches(id: ID.matchSampleRate, query: "ample"))
        // Every query word must match.
        XCTAssertTrue(SettingsSearch.matches(id: ID.matchSampleRate, query: "sample rate"))
        XCTAssertFalse(SettingsSearch.matches(id: ID.matchSampleRate, query: "sample karaoke"))
    }

    func testSectionHiddenWhenItHasNoMatches() {
        let ids = SettingsSearch.matchingIDs(query: "dop")
        XCTAssertEqual(ids, [ID.dsdPlayback])
        XCTAssertTrue(SettingsSearch.sectionHasMatch(.advanced, in: ids))
        for section in SettingsSearch.Section.allCases where section != .advanced {
            XCTAssertFalse(SettingsSearch.sectionHasMatch(section, in: ids), "\(section) should be hidden")
        }
        XCTAssertTrue(SettingsSearch.matchingIDs(query: "xyz").isEmpty)
    }

    func testUnavailableRowsNeverMatch() {
        // Hog Mode exists only on Mac: on iOS the view leaves it out of `available`.
        let iOSRows = SettingsSearch.allIDs.subtracting([ID.hogMode])
        let ids = SettingsSearch.matchingIDs(query: "hog", among: iOSRows)
        XCTAssertTrue(ids.isEmpty)
        XCTAssertFalse(SettingsSearch.advancedHasMatch(in: ids))
    }

    func testTier3MatchFlag() {
        XCTAssertTrue(SettingsSearch.advancedHasMatch(in: SettingsSearch.matchingIDs(query: "dsd")))
        XCTAssertTrue(SettingsSearch.advancedHasMatch(in: SettingsSearch.matchingIDs(query: "upsampling")))
        XCTAssertFalse(SettingsSearch.advancedHasMatch(in: SettingsSearch.matchingIDs(query: "zawgyi")))
        XCTAssertTrue(SettingsSearch.advancedHasMatch(in: SettingsSearch.matchingIDs(query: "")),
                      "Empty query keeps every section, including Tier 3")
    }

    func testDSDQueryShowsAllDSDRows() {
        let ids = SettingsSearch.matchingIDs(query: "dsd")
        for id in [ID.dsdPlayback, ID.dsdPCMRate, ID.dsdGain, ID.ultrasonicFilter] {
            XCTAssertTrue(ids.contains(id), id)
        }
        XCTAssertFalse(ids.contains(ID.replayGain))
    }

    // Build 27: the sync offset lives in Hi-Res Sync Controls only.
    func testSyncOffsetSearchLeadsToHiResSyncControls() {
        for query in ["offset", "multi-room sync offset", "latency", "lip sync", "ahead"] {
            XCTAssertTrue(SettingsSearch.matchingIDs(query: query).contains(ID.hiResSync), query)
        }
        XCTAssertFalse(SettingsSearch.entries.contains { $0.title == "Multi-Room Sync Offset" })
    }

    // Build 27: Match Output Sample Rate and Wireless Headroom are in Advanced.
    func testMatchRateAndHeadroomAreFoundInAdvanced() {
        let ids = SettingsSearch.matchingIDs(query: "match output sample rate")
        XCTAssertTrue(ids.contains(ID.matchSampleRate))
        XCTAssertTrue(SettingsSearch.advancedHasMatch(in: ids))
        let headroom = SettingsSearch.matchingIDs(query: "wireless headroom")
        XCTAssertTrue(headroom.contains(ID.wirelessHeadroom))
        XCTAssertTrue(SettingsSearch.advancedHasMatch(in: headroom))
    }

    // Build 28: one About row opens the About page; its contents are searchable.
    func testAboutRowIsFound() {
        for query in ["about", "version", "logo", "licence", "license", "decoders", "engine", "open source"] {
            XCTAssertTrue(SettingsSearch.matchingIDs(query: query).contains(ID.about), query)
        }
        XCTAssertEqual(SettingsSearch.entries.filter { $0.section == .about }.map(\.id), [ID.signingExpiry, ID.about])
    }

    // Build 30: a short first page; everything else stays one search away.
    func testFirstPageIsShortAndNothingIsLost() {
        // 12 rows plus the Advanced link.
        XCTAssertEqual(SettingsSearch.firstPageIDs, [
            ID.pureSound, ID.equalizer, ID.replayGain, ID.adaptiveLoudness,
            ID.wifiTransfer, ID.linkFolder, ID.backup, ID.hiResSync,
            ID.onlineLyrics, ID.nowPlayingBackground, ID.signingExpiry, ID.about,
        ])
        XCTAssertEqual(SettingsSearch.entries.first?.id, ID.pureSound)
        // The words of the rows that moved away or into a page still lead somewhere.
        let moved: [(String, String)] = [
            ("current output", ID.signalPath), ("output rate", ID.signalPath), ("device type", ID.signalPath),
            ("songs", ID.about), ("albums", ID.about), ("storage used", ID.about),
            ("clear cached lyrics", ID.onlineLyrics), ("save lrc", ID.onlineLyrics), ("synced lyrics only", ID.onlineLyrics),
            ("pre-amp", ID.replayGain), ("prevent clipping", ID.replayGain), ("untagged", ID.replayGain),
            ("scan loudness", ID.scanLoudness), ("rescan", ID.rescan), ("restart", ID.hiResSync),
            ("test tones", ID.testTones), ("reset", ID.resetDefaults), ("landscape", ID.landscape),
            ("max upsampling rate", ID.upsampling), ("spotlight", ID.spotlight), ("keep ready", ID.iPadStandby),
            ("open player", ID.macMirror), ("bit-perfect", ID.pureSound), ("original", ID.pureSound),
        ]
        for (query, id) in moved {
            XCTAssertTrue(SettingsSearch.matchingIDs(query: query).contains(id), query)
        }
    }

    func testLockScreenWhileSendingIsFound() {
        for query in ["lock screen", "airpods", "sending", "LOCK"] {
            XCTAssertTrue(SettingsSearch.matchingIDs(query: query).contains(ID.lockScreenWhileSending), query)
        }
        XCTAssertTrue(SettingsSearch.sectionHasMatch(.connect, in: SettingsSearch.matchingIDs(query: "sending")))
        // Rows the view leaves out (iPad, Mac) never match.
        let receiverRows = SettingsSearch.allIDs.subtracting([ID.lockScreenWhileSending])
        XCTAssertFalse(SettingsSearch.matchingIDs(query: "sending", among: receiverRows).contains(ID.lockScreenWhileSending))
    }

    func testVersionTextComesFromTheBundle() {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String
        let build = info["CFBundleVersion"] as? String
        XCTAssertNotNil(version)
        XCTAssertNotNil(build)
        XCTAssertEqual(AboutInfo.versionText(), "Version \(version ?? "") (\(build ?? ""))")
        XCTAssertEqual(build, "30")
    }

    func testEveryLicenceHasItsText() {
        XCTAssertFalse(OpenSourceLicence.all.isEmpty)
        XCTAssertEqual(Set(OpenSourceLicence.all.map(\.id)).count, OpenSourceLicence.all.count)
        for item in OpenSourceLicence.all {
            let texts = item.texts
            XCTAssertEqual(texts.count, item.assets.count, "\(item.name): a licence text is missing")
            for text in texts { XCTAssertGreaterThan(text.count, 500, item.name) }
        }
    }

    func testSectionIconsExistAndAreReadable() {
        for section in SettingsSearch.Section.allCases {
            guard let tile = SettingsTile.forSection(section) else {
                XCTAssertEqual(section, .about)
                XCTAssertNotNil(UIImage(named: "AppLogo"), "AppLogo image set")
                continue
            }
            XCTAssertNotNil(UIImage(systemName: tile.symbol), tile.symbol)
            XCTAssertGreaterThanOrEqual(tile.contrastWithWhite, 3, "\(section) tile contrast")
        }
    }
}
