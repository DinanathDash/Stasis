import smc_power
import XCTest
@testable import Stasis

final class SettingsSearchTests: XCTestCase {
    private let fullCapabilities = DeviceCapabilities(
        chargingControl: true,
        adapterControl: true,
        hasMagSafe: true,
        magsafeLEDControl: true,
        nativeMode: false
    )

    func testEmptyQueryReturnsAllTabs() {
        let tabs = SettingsSearchCatalog.tabs(matching: "   ", capabilities: fullCapabilities)
        XCTAssertEqual(tabs, SettingsTab.allCases)
    }

    func testTopicKeywordMatchesSpecificSectionAndTab() {
        let topics = SettingsSearchCatalog.topics(
            matching: "notch",
            capabilities: fullCapabilities
        )
        XCTAssertEqual(topics.map(\.id), [.generalNotchHUD])

        let tabs = SettingsSearchCatalog.tabs(matching: "notch", capabilities: fullCapabilities)
        XCTAssertEqual(tabs, [.general])
    }

    func testMultiTokenQueryMatchesAcrossTitleAndSettingKeywords() {
        let topics = SettingsSearchCatalog.topics(
            matching: "notch lock",
            capabilities: fullCapabilities
        )
        XCTAssertEqual(topics.map(\.id), [.generalNotchHUD])
    }

    func testCapabilityFilteringHidesUnavailableSections() {
        let noMagSafeNative = DeviceCapabilities(
            chargingControl: true,
            adapterControl: true,
            hasMagSafe: false,
            magsafeLEDControl: false,
            nativeMode: true
        )

        XCTAssertFalse(
            SettingsSearchCatalog.topics(matching: "magsafe led", capabilities: noMagSafeNative)
                .contains { $0.id == .chargingMagSafeLED }
        )
        XCTAssertTrue(
            SettingsSearchCatalog.topics(matching: "calibration", capabilities: noMagSafeNative).isEmpty
        )
        XCTAssertTrue(
            SettingsSearchCatalog.topics(matching: "magsafe led", capabilities: fullCapabilities)
                .contains { $0.id == .chargingMagSafeLED }
        )
        XCTAssertTrue(
            SettingsSearchCatalog.topics(matching: "calibration", capabilities: fullCapabilities)
                .contains { $0.id == .chargingCalibration }
        )
    }

    func testLocalizedStringsMatchThroughCustomLocalizer() {
        let topics = SettingsSearchCatalog.topics(
            matching: "Ruhezustand",
            capabilities: fullCapabilities,
            localize: { key in
                key == "Sleep Prevention" ? "Ruhezustand verhindern" : key
            }
        )
        XCTAssertEqual(topics.map(\.id), [.chargingSleepPrevention])
    }

    func testUnknownQueryReturnsEmptyResults() {
        XCTAssertTrue(
            SettingsSearchCatalog.tabs(matching: "nonexistent-xyz-setting", capabilities: fullCapabilities).isEmpty
        )
    }

    func testSearchResultMatchesTabsAndTopicsConsistentWithDirectQueries() {
        let empty = SettingsSearchCatalog.search(matching: "", capabilities: fullCapabilities)
        XCTAssertEqual(empty.visibleTabs, SettingsTab.allCases)
        XCTAssertTrue(empty.topics(for: .general).isEmpty)

        let results = SettingsSearchCatalog.search(matching: "notch", capabilities: fullCapabilities)
        XCTAssertEqual(
            results.visibleTabs,
            SettingsSearchCatalog.tabs(matching: "notch", capabilities: fullCapabilities)
        )
        XCTAssertEqual(
            results.topics(for: .general),
            SettingsSearchCatalog.topics(matching: "notch", in: .general, capabilities: fullCapabilities)
        )
        XCTAssertTrue(results.topics(for: .charging).isEmpty)
    }
}
