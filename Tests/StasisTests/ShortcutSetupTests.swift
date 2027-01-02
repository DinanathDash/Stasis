import smc_power
import XCTest
@testable import Stasis

@MainActor
final class ShortcutSetupTests: XCTestCase {
    func testSigningRequiresANonemptyTeamIdentifier() {
        XCTAssertEqual(ShortcutSigning(teamIdentifier: nil), .noTeamID)
        XCTAssertEqual(ShortcutSigning(teamIdentifier: "  "), .noTeamID)
        XCTAssertEqual(ShortcutSigning(teamIdentifier: "TESTTEAM01"), .teamSigned)
    }

    func testSetupCopiesCalibrationURLBeforeOpeningOnlyTheBlankEditor() {
        var events: [String] = []
        let setup = ShortcutSetup(
            copy: { text in
                events.append("copy \(text)")
                return true
            },
            open: { url in
                events.append("open \(url.absoluteString)")
                return true
            }
        )
        XCTAssertNil(setup.prepare("stasis://calibrate?action=start", createShortcut: true))
        XCTAssertEqual(events, ["copy stasis://calibrate?action=start", "open shortcuts://create-shortcut"])
    }

    func testCopyOnlyAndFailedCopyNeverOpenShortcuts() {
        var copied: [String] = []
        let setup = ShortcutSetup(
            copy: { text in
                copied.append(text)
                return copied.count == 1
            },
            open: { _ in
                XCTFail("Unexpected editor launch")
                return false
            }
        )
        XCTAssertNil(setup.prepare("stasis://status", createShortcut: false))
        XCTAssertEqual(setup.prepare("stasis://dashboard", createShortcut: true), .copy)
        XCTAssertEqual(copied, ["stasis://status", "stasis://dashboard"])
    }

    func testFailedEditorLaunchLeavesTheURLCopied() {
        var copied: String?
        let setup = ShortcutSetup(
            copy: { text in
                copied = text
                return true
            },
            open: { _ in false }
        )
        XCTAssertEqual(setup.prepare("stasis://status", createShortcut: true), .openEditor)
        XCTAssertEqual(copied, "stasis://status")
    }

    func testCalibrationNeedsBothControlsWithoutNativeLimitsOrDischargeOnlyFallback() {
        let cases: [(charging: Bool, adapter: Bool, native: Bool, fallback: Bool, supported: Bool)] = [
            (true, true, false, false, true),
            (false, true, false, false, false),
            (true, false, false, false, false),
            (false, false, false, false, false),
            (true, true, true, false, false),
            (true, true, false, true, false)
        ]
        for configuration in cases {
            let capabilities = DeviceCapabilities(
                chargingControl: configuration.charging, adapterControl: configuration.adapter,
                hasMagSafe: false, magsafeLEDControl: false, nativeMode: configuration.native,
                dischargeOnlyFallback: configuration.fallback
            )
            let urls = ShortcutItem.available(for: capabilities, chargeLimit: 80).map(\.urlString)
            XCTAssertEqual(urls.contains("stasis://calibrate?action=start"), configuration.supported)
            XCTAssertEqual(urls.contains("stasis://calibrate?action=cancel"), configuration.supported)
            XCTAssertEqual(ShortcutItem.calibrationNotice(for: capabilities) == nil, configuration.supported)
            XCTAssertEqual(urls.contains("stasis://sleep-while-discharging?enable=true"), configuration.charging || configuration.adapter)

            let active = ShortcutItem.available(for: capabilities, chargeLimit: 80, calibrationInProgress: true)
            XCTAssertTrue(active.contains { $0.urlString == "stasis://calibrate?action=cancel" })
        }
    }

    func testDischargeOnlyFallbackHidesSailingAndHeatProtectionDespiteReportedChargingControl() {
        for fallback in [false, true] {
            let capabilities = DeviceCapabilities(
                chargingControl: true, adapterControl: true, hasMagSafe: false,
                magsafeLEDControl: false, nativeMode: false, dischargeOnlyFallback: fallback
            )
            let urls = ShortcutItem.available(for: capabilities, chargeLimit: 85).map(\.urlString)
            XCTAssertEqual(urls.contains("stasis://sailing?enable=true"), !fallback)
            XCTAssertEqual(urls.contains("stasis://sailing-limit?value=5"), !fallback)
            XCTAssertEqual(urls.contains("stasis://heat-protection?enable=true"), !fallback)
            XCTAssertEqual(urls.contains("stasis://heat-protection-limit?value=35"), !fallback)
            XCTAssertTrue(urls.contains("stasis://topup?enable=true"))
            XCTAssertTrue(urls.contains("stasis://force-discharge?enable=true"))
        }
    }

    func testNativeModeOmitsUnsupportedExamplesAndRespectsSailingLimit() {
        let capabilities = DeviceCapabilities(
            chargingControl: true, adapterControl: true, hasMagSafe: true,
            magsafeLEDControl: false, nativeMode: true
        )
        let urls = ShortcutItem.available(for: capabilities, chargeLimit: 80).map(\.urlString)
        XCTAssertEqual(urls.first, "stasis://status")
        XCTAssertEqual(Set(urls), [
            "stasis://status", "stasis://dashboard", "stasis://menu",
            "stasis://charge-limit?value=80", "stasis://sleep-while-discharging?enable=true"
        ])
        let higherLimit = ShortcutItem.available(for: capabilities, chargeLimit: 85).map(\.urlString)
        XCTAssertTrue(higherLimit.contains("stasis://sailing?enable=true"))
        XCTAssertTrue(higherLimit.contains("stasis://sailing-limit?value=5"))
    }
}
