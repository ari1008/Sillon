import XCTest
@testable import YourPods

/// The two switches: What's New on the Home Screen settings, and News from YourPods for a listener
/// with no YourPods account.
final class WhatsNewSettingsViewTests: XCTestCase {

    private func compact(_ path: String) throws -> String {
        let source = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
        return String(SourceScanning.masked(source).filter { !$0.isWhitespace })
    }

    /// Beside Top Shows, in its own section with the footer; the label is the card's heading.
    func test_homeScreenSettings_haveTheWhatsNewSwitch_withItsFooter() throws {
        let view = try compact("YourPods/YourPods/Views/Settings/HomeLayoutSettingsView.swift")
        XCTAssertTrue(view.contains("Section{Toggle(isOn:$editableSettings.showWhatsNewOnHome){Text(WhatsNewCopy.title)}}footer:{Text(WhatsNewCopy.showOnHomeFooter)}"),
                      "the switch, its label and its footer")
        let topShows = try XCTUnwrap(view.range(of: "$editableSettings.showTopShowsOnHome"))
        let whatsNew = try XCTUnwrap(view.range(of: "$editableSettings.showWhatsNewOnHome"))
        XCTAssertLessThan(topShows.lowerBound, whatsNew.lowerBound, "right after Top Shows")
    }

    // MARK: - News from YourPods

    /// Les nouvelles venaient du site de YourPods : Sillon ne les demande pas et n'en montre pas l'interrupteur, quel que soit le compte.
    func test_newsAreNeverFetched_andTheirSwitchIsNeverShown() {
        for optIn in [false, true] {
            for host in [nil, "gpodder.example", "yourpods.app"] as [String?] {
                let inputs = AnnouncementGateInputs(firebaseSignedIn: false, ultraOnlyModeStored: false,
                                                    activeServerHost: host, newsFromYourPodsOptIn: optIn)
                XCTAssertFalse(inputs.mayFetch)
                XCTAssertFalse(AnnouncementFetchPolicy.showsNewsSwitch(inputs))
            }
        }
    }

    /// Right after the account section, deciding for itself; on turns on one refresh, through the store's held foreground refresh,
    /// and off cancels a refresh in flight.
    func test_settings_placeTheNewsRowAfterTheAccountSection() throws {
        let settings = try compact("YourPods/YourPods/Views/SettingsView.swift")
        XCTAssertTrue(settings.contains("NewsFromYourPodsSettingsRow()ProNudgeRow()"), "after the account section, before Pro")
        let row = try compact("YourPods/YourPods/Views/Settings/NewsFromYourPodsSettingsRow.swift")
        XCTAssertTrue(row.contains("ifAnnouncementFetchPolicy.showsNewsSwitch(AnnouncementGateInputs.read(from:settings))"))
        XCTAssertTrue(row.contains("Text(WhatsNewCopy.newsSwitch)"))
        XCTAssertTrue(row.contains("footer:{Text(WhatsNewCopy.newsSwitchFooter)}"))
        XCTAssertTrue(row.contains("settings.newsFromYourPodsOptIn=on"))
        XCTAssertTrue(row.contains("ifon{store?.appBecameActive()}else{store?.newsFromYourPodsTurnedOff()}"),
                      "on asks once; off closes the gate at once and cancels a refresh in flight")
    }
}
