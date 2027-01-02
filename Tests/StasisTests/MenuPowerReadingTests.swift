import IOKit.ps
import XCTest
@testable import Stasis

@MainActor
final class MenuPowerReadingTests: XCTestCase {
    private var adapter: AdapterMetrics {
        AdapterMetrics(
            adapterConnected: true, adapterCapacityWatts: 67,
            adapterVoltage: 20, adapterCurrent: 2, adapterPower: 40
        )
    }

    private var battery: BatteryMetrics {
        var metrics = BatteryMetrics()
        metrics.powerSampleTime = 100
        metrics.powerSnapshot = DashboardBatterySnapshot(
            properties: [
                "ExternalConnected": true, "Voltage": 12_000, "Amperage": 1_000,
                "CycleCount": 0, "PowerTelemetryData": ["SystemPowerIn": 30_000]
            ],
            powerInfo: [kIOPSCurrentCapacityKey: 0, kIOPSIsChargingKey: true, kIOPSTimeToFullChargeKey: 110]
        )
        metrics.hasPowerReading = true
        metrics.batteryVoltage = 12
        metrics.batteryCurrent = 1.5
        metrics.batteryPower = 18
        return metrics
    }

    func testReopeningDuringCancellationUsesCurrentSystemSampleAndQueuesOneRead() throws {
        var gate = PowerPollGate()
        let previous = try XCTUnwrap(gate.begin(fastPolling: true))
        gate.cancelPending()
        XCTAssertNil(gate.begin(fastPolling: true))
        XCTAssertNil(gate.begin(fastPolling: true))
        XCTAssertFalse(gate.accepts(previous, cancelled: true))
        XCTAssertTrue(gate.finish())

        let immediate = PowerTelemetry.current(battery: battery, adapter: adapter, helperSampleTime: nil, uptime: 100.1)
        XCTAssertEqual(immediate.macWatts, 18)
        XCTAssertEqual(immediate.chargePercent, 0)
        XCTAssertEqual(immediate.cycleCount, 0)
        XCTAssertEqual(immediate.minutesRemaining, 110)
        XCTAssertFalse(immediate.hasHelperReading)

        let next = try XCTUnwrap(gate.begin(fastPolling: true))
        XCTAssertTrue(gate.accepts(next, cancelled: false))
        XCTAssertFalse(gate.finish())
        let recovered = PowerTelemetry.current(battery: battery, adapter: adapter, helperSampleTime: 100.2, uptime: 100.3)
        XCTAssertEqual(recovered.macWatts, 22)
        XCTAssertTrue(recovered.hasHelperReading)
    }

    func testClosingCancelsQueuedReadAndWakeRejectsOldReply() throws {
        var gate = PowerPollGate()
        let token = try XCTUnwrap(gate.begin(fastPolling: false))
        XCTAssertNil(gate.begin(fastPolling: true))
        gate.cancelPending()
        gate.invalidate()
        XCTAssertFalse(gate.accepts(token, cancelled: false))
        XCTAssertFalse(gate.finish())
        XCTAssertNotNil(gate.begin(fastPolling: false))
        XCTAssertNil(gate.begin(fastPolling: false))
        XCTAssertFalse(gate.finish())
    }

    func testFreshnessWindowsExpireIndependentlyAndRecover() {
        var metrics = battery
        func sample(_ uptime: TimeInterval, helper: TimeInterval?) -> PowerTelemetry {
            PowerTelemetry.current(battery: metrics, adapter: adapter, helperSampleTime: helper, uptime: uptime)
        }
        XCTAssertEqual(sample(103.9, helper: 100).macWatts, 22)
        XCTAssertEqual(sample(104, helper: 100).macWatts, 18)
        XCTAssertNil(sample(105.1, helper: 100).macWatts)
        metrics.powerSampleTime = 106
        XCTAssertEqual(sample(106, helper: 100).macWatts, 18)
        metrics.powerSnapshot = DashboardBatterySnapshot(properties: [
            "ExternalConnected": true, "Voltage": 12_000, "Amperage": 1_000,
            "PowerTelemetryData": ["SystemLoad": 15_000]
        ])
        let missingInput = sample(106.1, helper: nil)
        XCTAssertEqual(missingInput.batteryWatts, 12)
        XCTAssertNil(missingInput.adapterWatts)
        XCTAssertNil(missingInput.flow)
        XCTAssertEqual(sample(106.2, helper: 106.1).macWatts, 22)
    }

    func testRoundedInputFallsBackToMeasuredPairAndCableLossRejectsOldPower() {
        var metrics = battery
        var rounded = adapter
        rounded.adapterCurrent = 0
        rounded.adapterPower = 0
        let reading = PowerTelemetry.current(battery: metrics, adapter: rounded, helperSampleTime: 100, uptime: 101)
        XCTAssertEqual(reading.macWatts, 18)
        XCTAssertEqual(reading.adapterWatts, 30)
        XCTAssertEqual(reading.batteryWatts, 12)
        metrics.powerSnapshot = DashboardBatterySnapshot(properties: [
            "ExternalConnected": false, "Voltage": 12_000, "Amperage": -1_000,
            "PowerTelemetryData": ["SystemPowerIn": 30_000]
        ])
        let unplugged = PowerTelemetry.current(battery: metrics, adapter: adapter, helperSampleTime: 100, uptime: 102)
        XCTAssertEqual(unplugged.powerSource, .battery)
        XCTAssertEqual(unplugged.adapterWatts, 0)
        XCTAssertEqual(unplugged.batteryWatts, -12)
        XCTAssertEqual(unplugged.macWatts, 12)
    }

    func testMenuDoesNotInventMissingVoltageOrCurrent() {
        XCTAssertEqual(MenuViewModel.electricalReading(volts: nil, amps: nil, watts: nil), String(localized: "Unknown"))
        let watts = 30.0.formatted(.number.precision(.fractionLength(2)))
        XCTAssertEqual(MenuViewModel.electricalReading(volts: nil, amps: nil, watts: 30), "\(watts)W")
    }

    func testFreshReaderSurvivesExpiredOrMissingRegistryWithoutReusingMetadata() {
        var metrics = battery
        metrics.outputPorts = [OutputPortPower(portIndex: 1, powerWatts: 8)]
        metrics.externalConnected = true
        metrics.hasPowerSourceData = true
        metrics.batteryPercentage = 60
        metrics.batteryTemperature = 34
        for timestamp in [100.0, nil] {
            metrics.powerSampleTime = timestamp
            let reading = PowerTelemetry.current(battery: metrics, adapter: adapter, helperSampleTime: 105.9, uptime: 106)
            XCTAssertTrue(reading.hasHelperReading)
            XCTAssertEqual(reading.adapterWatts, 40)
            XCTAssertEqual(reading.batteryWatts, 18)
            XCTAssertEqual(reading.macWatts, 22)
            XCTAssertEqual(reading.powerSource, .acAdapter)
            XCTAssertNil(reading.adapterRatedWatts)
            XCTAssertNil(reading.outputPorts)
            XCTAssertNil(reading.chargePercent)
            XCTAssertNil(reading.temperatureCelsius)
            XCTAssertNil(reading.minutesRemaining)
            XCTAssertNil(reading.cycleCount)
        }
        metrics.batteryCurrent = -1
        metrics.batteryPower = -12
        let discharging = PowerTelemetry.current(
            battery: metrics, adapter: AdapterMetrics(adapterConnected: true), helperSampleTime: 105.9, uptime: 106
        )
        XCTAssertEqual(discharging.powerSource, .battery)
        XCTAssertNil(discharging.adapterConnected)
        XCTAssertEqual(discharging.macWatts, 12)
    }

    func testWakeInvalidationAndDisconnectCannotRestoreOldPositiveReadings() {
        var metrics = battery
        metrics.powerSampleTime = nil
        for timestamp in [nil, 102.0, 107.0] {
            let stale = PowerTelemetry.current(battery: metrics, adapter: adapter, helperSampleTime: timestamp, uptime: 106)
            XCTAssertNil(stale.adapterWatts)
            XCTAssertNil(stale.batteryWatts)
            XCTAssertNil(stale.flow)
            XCTAssertEqual(MenuViewModel.formatPowerSourceText(for: stale), String(localized: "Unknown"))
        }
        metrics.hasPowerReading = false
        let invalid = PowerTelemetry.current(battery: metrics, adapter: adapter, helperSampleTime: 105.9, uptime: 106)
        XCTAssertNil(invalid.flow)
        metrics.hasPowerReading = true
        metrics.powerSampleTime = 106
        metrics.powerSnapshot = DashboardBatterySnapshot(properties: ["RawExternalConnected": false])
        let unplugged = PowerTelemetry.current(battery: metrics, adapter: adapter, helperSampleTime: 105.9, uptime: 106)
        XCTAssertEqual(unplugged.adapterWatts, 0)
        XCTAssertNil(unplugged.batteryWatts)
        XCTAssertNil(unplugged.flow)
        XCTAssertEqual(MenuViewModel.formatPowerSourceText(for: unplugged), String(localized: "Battery"))
    }

    func testPowerSourceRowFollowsDiagramOnReconnectAndFallsBackToConnection() {
        var metrics = battery
        metrics.externalConnected = true
        metrics.batteryCurrent = -1
        metrics.batteryPower = -12
        func sample() -> PowerTelemetry {
            PowerTelemetry.current(battery: metrics, adapter: adapter, helperSampleTime: nil, uptime: 101)
        }
        let reconnected = sample()
        let capacity = adapter.adapterCapacityWatts
        let label = String(localized: "Power Adapter (\(capacity) W)")
        XCTAssertEqual(reconnected.batteryWatts, 12)
        XCTAssertEqual(reconnected.powerSource, .acAdapter)
        XCTAssertEqual(reconnected.flow?.inputs.map(\.endpoint), [.adapter])
        XCTAssertEqual(MenuViewModel.formatPowerSourceText(for: reconnected), label)

        metrics.powerSnapshot = DashboardBatterySnapshot(properties: ["ExternalConnected": true])
        let connected = sample()
        XCTAssertNil(connected.flow)
        XCTAssertEqual(MenuViewModel.formatPowerSourceText(for: connected), label)

        metrics.powerSnapshot = DashboardBatterySnapshot(properties: [
            "ExternalConnected": true, "Voltage": 12_000, "Amperage": -30,
            "PowerTelemetryData": ["SystemPowerIn": 30_000]
        ])
        let assisted = sample()
        XCTAssertEqual(assisted.powerSource, .both)
        XCTAssertEqual(assisted.flow?.inputs.map(\.endpoint), [.adapter, .battery])
        XCTAssertEqual(
            MenuViewModel.formatPowerSourceText(for: assisted),
            String(localized: "Battery & Power Adapter (\(capacity) W)")
        )
    }
}
