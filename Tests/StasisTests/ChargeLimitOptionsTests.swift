import XCTest
import smc_power

final class ChargeLimitOptionsTests: XCTestCase {
    private func device(control: Bool = true, native: [Int]? = nil, fallback: Bool = false) -> DeviceCapabilities {
        DeviceCapabilities(chargingControl: control, adapterControl: fallback,
                           hasMagSafe: false, magsafeLEDControl: false,
                           nativeMode: native != nil, nativeLimits: native ?? [],
                           dischargeOnlyFallback: fallback)
    }

    func testNativeUsesAdvertisedStepsOnly() {
        let mac = device(native: [100, 91, 80, 91, 75, 110])
        XCTAssertEqual(mac.chargeLimits, [80, 91, 100])
        XCTAssertFalse(mac.chargeLimits.contains(90))
        XCTAssertEqual(mac.effectiveChargeLimit(65), 80)
        XCTAssertEqual(mac.effectiveChargeLimit(94), 91)
    }

    func testSailingDropsUseTheEffectiveTargetForAnOldPreference() {
        let mac = device(native: [80, 85, 91, 100])
        XCTAssertEqual(mac.nativeSailingDrops(for: 94), [6, 11])
        XCTAssertTrue(mac.nativeSailingDrops(for: 72).isEmpty)
        XCTAssertTrue(device().nativeSailingDrops(for: 85).isEmpty)
    }

    func testLegacyAllowsExactPercentages() {
        XCTAssertEqual(device().chargeLimits, Array(50...100))
        XCTAssertEqual(device(control: false, fallback: true).effectiveChargeLimit(72), 72)
    }

    func testUnknownCapabilitiesFailClosed() {
        XCTAssertTrue(device(control: false).chargeLimits.isEmpty)
        XCTAssertNil(device(native: []).effectiveChargeLimit(90))
    }
}
