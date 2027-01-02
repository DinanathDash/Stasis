import AppIntents
import smc_power
import XCTest
@testable import Stasis

@MainActor
final class ShortcutRoutingTests: XCTestCase {
    func testNativeActionsDeclareTheirDialogsAndTextOutput() {
        func check<Intent: AppIntent>(_ intent: Intent.Type)
            where Intent.PerformResult: ProvidesDialog & ReturnsValue<String> {
            XCTAssertTrue(intent.isDiscoverable, String(describing: intent))
        }

        check(CancelCalibrationIntent.self)
        check(GetBatteryStatusIntent.self)
        check(OpenDashboardIntent.self)
        check(SetChargeLimitIntent.self)
        check(SetHeatProtectionLimitIntent.self)
        check(SetSailingModeLimitIntent.self)
        check(StartCalibrationIntent.self)
        check(ToggleForceDischargeIntent.self)
        check(ToggleHeatProtectionIntent.self)
        check(ToggleMagSafeLEDControlIntent.self)
        check(ToggleSailingModeIntent.self)
        check(ToggleSleepWhileDischargingIntent.self)
        check(ToggleTopUpIntent.self)
    }

    func testLaunchQueuesURLsUntilStartupCanBeAwaited() throws {
        let status = try XCTUnwrap(URL(string: "stasis://status"))
        let menu = try XCTUnwrap(URL(string: "stasis://menu"))
        var queue = LaunchURLQueue()
        var delivered: [URL] = []
        queue.receive([status])
        queue.receive([menu])
        XCTAssertTrue(delivered.isEmpty)
        queue.startDelivery { delivered.append($0) }
        XCTAssertEqual(delivered, [status, menu])
        queue.receive([menu, status])
        XCTAssertEqual(delivered, [status, menu, menu, status])
    }

    func testManualControlsAndAliasesRespectNativeCharging() {
        let aliases: [(StasisURLCommand, [String])] = [
            (.topUp, ["topup", "toggle-top-up"]),
            (.forceDischarge, ["force-discharge", "toggle-force-discharge"]),
            (.heatProtection, ["heat-protection", "toggle-heat-protection"]),
            (.heatLimit, ["heat-protection-limit", "set-heat-protection-limit", "heat-limit"]),
        ]
        for (expected, names) in aliases {
            for name in names {
                let command = StasisURLCommand(name: name, queryItems: [])
                XCTAssertEqual(command, expected)
                XCTAssertNotNil(command.unavailableReason(nativeMode: true, chargeLimit: 85))
                XCTAssertNil(command.unavailableReason(nativeMode: false, chargeLimit: 85))
            }
        }
    }

    func testCalibrationRequiresDischargeAndInhibitControls() {
        for charging in [true, false] {
            for adapter in [true, false] {
                for native in [true, false] {
                    for fallback in [true, false] {
                        let capabilities = DeviceCapabilities(
                            chargingControl: charging, adapterControl: adapter,
                            hasMagSafe: false, magsafeLEDControl: false,
                            nativeMode: native, dischargeOnlyFallback: fallback
                        )
                        XCTAssertEqual(
                            CalibrationShortcut.supportsCalibration(capabilities),
                            charging && adapter && !native && !fallback
                        )
                    }
                }
            }
        }
    }

    func testCalibrationRequiresAReadingForTheSelectedPercentage() {
        var metrics = BatteryMetrics()
        XCTAssertFalse(CalibrationShortcut.hasReading(metrics, useHardwarePercentage: false))
        metrics.batteryPercentage = 50
        metrics.powerSampleTime = ProcessInfo.processInfo.systemUptime
        XCTAssertFalse(CalibrationShortcut.hasReading(metrics, useHardwarePercentage: false))
        metrics.hasPowerSourceData = true
        XCTAssertTrue(CalibrationShortcut.hasReading(metrics, useHardwarePercentage: false))
        XCTAssertFalse(CalibrationShortcut.hasReading(metrics, useHardwarePercentage: true))
        metrics.hardwareBatteryPercentage = 14
        metrics.batteryPercentage = 0
        XCTAssertTrue(CalibrationShortcut.hasReading(metrics, useHardwarePercentage: true))
        XCTAssertFalse(CalibrationShortcut.hasReading(metrics, useHardwarePercentage: false))
        metrics.hardwareBatteryPercentage = 101
        XCTAssertFalse(CalibrationShortcut.hasReading(metrics, useHardwarePercentage: true))
    }

    func testCalibrationRejectsStaleAndMissingSampleTimes() {
        var metrics = BatteryMetrics()
        metrics.hasPowerSourceData = true
        metrics.batteryPercentage = 60
        XCTAssertFalse(CalibrationShortcut.hasReading(metrics, useHardwarePercentage: false, now: 10))
        metrics.powerSampleTime = 10
        XCTAssertFalse(CalibrationShortcut.hasReading(metrics, useHardwarePercentage: false, now: 9))
        XCTAssertTrue(CalibrationShortcut.hasReading(metrics, useHardwarePercentage: false, now: 15))
        XCTAssertFalse(CalibrationShortcut.hasReading(metrics, useHardwarePercentage: false, now: 16))
    }

    func testCancellationInvalidatesOnlyEarlierRequests() {
        let pending = CalibrationShortcut()
        XCTAssertTrue(pending.canStart(hasActiveOverride: false, isIdle: true))
        CalibrationShortcut.cancelPendingStarts()
        XCTAssertFalse(pending.canStart(hasActiveOverride: false, isIdle: true))
        XCTAssertTrue(CalibrationShortcut().canStart(hasActiveOverride: false, isIdle: true))
    }

    func testCalibrationCannotTakeOverAnActiveOverrideOrCycle() {
        let request = CalibrationShortcut()
        XCTAssertFalse(request.canStart(hasActiveOverride: true, isIdle: true))
        XCTAssertFalse(request.canStart(hasActiveOverride: false, isIdle: false))
    }

    func testDischargeOnlyFallbackBlocksUnsupportedFeaturesButAllowsDisabling() {
        for command in [StasisURLCommand.heatProtection, .sailing, .sailingLimit, .heatLimit] {
            XCTAssertNotNil(command.unavailableReason(nativeMode: false, chargeLimit: 85, dischargeOnlyFallback: true))
        }
        for command in [StasisURLCommand.heatProtection, .sailing] {
            XCTAssertNil(command.unavailableReason(nativeMode: false, chargeLimit: 85, dischargeOnlyFallback: true, disabling: true))
            XCTAssertNil(command.unavailableReason(nativeMode: true, chargeLimit: 80, disabling: true))
        }
    }

    func testCalibrationRequiresExplicitStart() {
        for name in ["calibration", "calibrate", "start-calibration"] {
            let start = StasisURLCommand(name: name, queryItems: [URLQueryItem(name: "ACTION", value: "START")])
            XCTAssertEqual(start, .startCalibration)
            for invalid in [nil, "", "invalid"] {
                XCTAssertEqual(StasisURLCommand(name: name, queryItems: [URLQueryItem(name: "action", value: invalid)]), .unknown)
            }
            XCTAssertEqual(StasisURLCommand(name: name, queryItems: [
                URLQueryItem(name: "action", value: "stop"),
                URLQueryItem(name: "Action", value: "start"),
            ]), .unknown)
        }
        XCTAssertEqual(StasisURLCommand(name: "calibrate", queryItems: []), .unknown)
        XCTAssertEqual(StasisURLCommand(name: "calibration", queryItems: []), .unknown)
        XCTAssertEqual(StasisURLCommand(name: "start-calibration", queryItems: []), .startCalibration)
    }

    func testCancellationRemainsAvailableWithoutControls() {
        for name in ["calibration", "calibrate"] {
            for action in ["cancel", "stop"] {
                let command = StasisURLCommand(name: name, queryItems: [URLQueryItem(name: "action", value: action)])
                XCTAssertEqual(command, .cancelCalibration)
                XCTAssertNil(command.unavailableReason(nativeMode: true, chargeLimit: 80))
            }
        }
        XCTAssertEqual(StasisURLCommand(name: "cancel-calibration", queryItems: []), .cancelCalibration)
    }

    func testStatusAndWindowRoutesRemainAvailableInNativeMode() {
        for name in ["status", "battery", "battery-status", "menu", "menubar", "dialog", "open-menu", "dashboard", "open-dashboard", "settings"] {
            let command = StasisURLCommand(name: name, queryItems: [])
            XCTAssertNotEqual(command, .unknown)
            XCTAssertNil(command.unavailableReason(nativeMode: true, chargeLimit: 80))
        }
    }

    func testSailingRangeRequiresRoomAboveNativeFloor() {
        for name in ["sailing-limit", "set-sailing-mode-limit"] {
            let command = StasisURLCommand(name: name, queryItems: [])
            XCTAssertNotNil(command.unavailableReason(nativeMode: true, chargeLimit: 80))
            XCTAssertNil(command.unavailableReason(nativeMode: true, chargeLimit: 85))
            XCTAssertNil(command.unavailableReason(nativeMode: false, chargeLimit: 80))
        }
    }
}
