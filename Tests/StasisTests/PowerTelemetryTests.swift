import IOKit.ps
import XCTest
@testable import Stasis

@MainActor
final class PowerTelemetryTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 700_000_000)

    func testMissingDataAndAmbiguousServiceDefaultsStayUnavailable() {
        var battery = BatteryMetrics()
        battery.rawBatteryHealth = 100
        battery.hardwareBatteryPercentage = 62
        battery.systemInputPower = 18
        let reading = PowerTelemetry(battery: battery, adapter: AdapterMetrics())
        XCTAssertNil(reading.chargePercent)
        XCTAssertNil(reading.hardwarePercent)
        XCTAssertNil(reading.healthPercent)
        XCTAssertNil(reading.cycleCount)
        XCTAssertNil(reading.isCharging)
        XCTAssertNil(reading.temperatureCelsius)
        XCTAssertNil(reading.batteryWatts)
        XCTAssertNil(reading.adapterWatts)
        XCTAssertNil(reading.outputWatts)
        XCTAssertNil(reading.powerSource)
        XCTAssertNil(reading.flow)
        XCTAssertEqual(PowerHistory.Activity(reading), .unavailable)
    }

    func testPartialPowerSourceDescriptionDoesNotConfirmDischarge() {
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        func reading(_ properties: [String: Any], _ info: [String: Any]) -> PowerTelemetry {
            let snapshot = DashboardBatterySnapshot(properties: properties, powerInfo: info)
            return PowerTelemetry(battery: battery, adapter: AdapterMetrics(), snapshot: snapshot)
        }
        let partial = reading([:], [kIOPSCurrentCapacityKey: 60])
        XCTAssertNil(partial.adapterConnected)
        XCTAssertNil(partial.isCharging)
        XCTAssertNil(partial.powerSource)
        XCTAssertEqual(PowerHistory.Activity(partial), .unavailable)
        let zero = reading(["PowerTelemetryData": ["SystemPowerIn": 0]], [:])
        XCTAssertEqual(zero.adapterWatts, 0)
        XCTAssertNil(zero.adapterConnected)
        XCTAssertNil(zero.powerSource)
        let unplugged = reading([:], [kIOPSPowerSourceStateKey: kIOPSBatteryPowerValue])
        XCTAssertEqual(unplugged.adapterConnected, false)
        XCTAssertEqual(unplugged.powerSource, .battery)
    }

    func testOfflineReadingsReplaceStaleHelperValuesAndKeepSignedBalance() {
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.batteryPercentage = 68
        battery.currentCapacity = 3000
        battery.maxCapacity = 5000
        battery.batteryPower = 23
        battery.batteryVoltage = 14
        battery.outputPorts = [OutputPortPower(portIndex: 2, powerWatts: 2)]
        let adapter = AdapterMetrics(
            adapterConnected: true, adapterCapacityWatts: 96, adapterVoltage: 20,
            adapterCurrent: 2, adapterPower: 40
        )
        let snapshot = DashboardBatterySnapshot(properties: [
            "Voltage": 12000, "Amperage": -500, "Temperature": 3045,
            "PowerTelemetryData": ["SystemPowerIn": 4000, "SystemLoad": 10000],
            "CycleCount": 0, "AppleRawMaxCapacity": 5000, "DesignCapacity": 5000,
        ])
        let reading = PowerTelemetry(battery: battery, adapter: adapter, snapshot: snapshot)
        XCTAssertEqual(reading.chargePercent, 68)
        XCTAssertEqual(reading.hardwarePercent, 60)
        XCTAssertEqual(reading.cycleCount, 0)
        XCTAssertEqual(reading.healthPercent, 100)
        XCTAssertEqual(reading.healthSource, .estimated)
        XCTAssertEqual(reading.temperatureCelsius, 30.45)
        XCTAssertEqual(reading.batteryVolts, 12)
        XCTAssertEqual(reading.batteryAmps, -0.5)
        XCTAssertEqual(reading.batteryWatts, -6)
        XCTAssertEqual(reading.adapterWatts, 4)
        XCTAssertEqual(reading.adapterRatedWatts, 96)
        XCTAssertEqual(reading.powerSource, .both)
        XCTAssertEqual(reading.macWatts, 8)
        XCTAssertNil(reading.adapterVolts)
        XCTAssertNil(reading.adapterAmps)
    }

    func testOfflineMissingInputIsDistinctFromZeroAndDisconnection() {
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.osBatteryCurrent = -1
        battery.systemInputPower = 20
        func reading(_ properties: [String: Any]) -> PowerTelemetry {
            var values = properties
            values["Voltage"] = 12000
            return PowerTelemetry(
                battery: battery, adapter: AdapterMetrics(), snapshot: DashboardBatterySnapshot(properties: values)
            )
        }

        let unknown = reading([
            "RawExternalConnected": true, "ExternalConnected": false, "PowerTelemetryData": ["SystemLoad": 20000],
        ])
        XCTAssertEqual(unknown.adapterConnected, true)
        XCTAssertEqual(unknown.batteryWatts, -12)
        XCTAssertNil(unknown.adapterWatts)
        XCTAssertNil(unknown.powerSource)
        XCTAssertNil(unknown.flow)
        let cut = reading(["RawExternalConnected": true, "PowerTelemetryData": ["SystemPowerIn": 0]])
        XCTAssertEqual(cut.adapterWatts, 0)
        XCTAssertEqual(cut.powerSource, .battery)
        XCTAssertEqual(cut.macWatts, 12)
        let unplugged = reading(["ExternalConnected": false])
        XCTAssertEqual(unplugged.adapterConnected, false)
        XCTAssertEqual(unplugged.macWatts, 12)
    }

    func testTimeToEmptyUsesVerifiedUnitsAndRejectsAttachedOrConflictingStates() {
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.timeRemaining = 1800
        func estimate(
            _ properties: [String: Any], info: [String: Any] = [:], seconds: TimeInterval? = nil
        ) -> Int? {
            let snapshot = DashboardBatterySnapshot(
                properties: properties, powerInfo: info, estimateSeconds: seconds
            )
            return PowerTelemetry(battery: battery, adapter: AdapterMetrics(), snapshot: snapshot).minutesRemaining
        }

        let unplugged = ["ExternalConnected": false]
        XCTAssertNil(PowerTelemetry(battery: battery, adapter: AdapterMetrics()).minutesRemaining)
        XCTAssertNil(estimate(unplugged))
        XCTAssertNil(estimate(unplugged, seconds: -1))
        XCTAssertNil(estimate(unplugged, seconds: .infinity))
        XCTAssertEqual(estimate(unplugged, seconds: 1800), 30)
        XCTAssertEqual(estimate(unplugged, info: [kIOPSTimeToEmptyKey: 81], seconds: 1800), 81)
        XCTAssertEqual(estimate(["ExternalConnected": false, "TimeRemaining": 115]), 115)
        XCTAssertEqual(estimate(["ExternalConnected": false, "TimeRemaining": 65535,
                                 "BatteryData": ["AvgTimeToEmpty": 59]]), 59)
        XCTAssertNil(estimate(["ExternalConnected": false, "RawExternalConnected": true], seconds: 1800))
        XCTAssertNil(estimate(["ExternalConnected": false, "IsCharging": true], seconds: 1800))
        XCTAssertNil(estimate(["ExternalConnected": false, "Voltage": 12000, "Amperage": 1000], seconds: 1800))
        battery.isCharging = true
        battery.externalConnected = true
        XCTAssertEqual(estimate(["AvgTimeToFull": 38, "IsCharging": true]), 38)
        XCTAssertNil(estimate(["AvgTimeToFull": 38, "IsCharging": false]))
        XCTAssertNil(estimate(["AvgTimeToFull": 2881]))
    }

    func testHelperBalanceUsesMeasuredInputAndRejectsIncompletePorts() {
        var battery = BatteryMetrics()
        battery.hasPowerReading = true
        battery.batteryVoltage = 12
        battery.batteryCurrent = 1
        battery.batteryPower = 12
        battery.rawBatteryHealth = 88
        battery.calibratedBatteryHealth = 91
        let adapter = AdapterMetrics(
            adapterConnected: true, adapterCapacityWatts: 100, adapterVoltage: 20,
            adapterCurrent: 1, adapterPower: 20
        )
        let charging = PowerTelemetry(battery: battery, adapter: adapter)
        XCTAssertEqual(charging.powerSource, .acAdapter)
        XCTAssertEqual(charging.healthSource, .reported)
        XCTAssertEqual(charging.healthPercent, 91)
        XCTAssertEqual(charging.macWatts, 8)
        battery.outputPorts = [.init(portIndex: 1, powerWatts: 3), .init(portIndex: 1, powerWatts: 2)]
        let incomplete = PowerTelemetry(battery: battery, adapter: adapter)
        XCTAssertNil(incomplete.outputWatts)
        XCTAssertNil(incomplete.macWatts)
    }

    func testRoundedAdapterCurrentUsesWholeIOKitBalanceWithoutFlicker() {
        let dashboard = DashboardTelemetry()
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.externalConnected = true
        battery.hasPowerReading = true
        battery.batteryVoltage = 12.6
        let snapshot = DashboardBatterySnapshot(properties: [
            "ExternalConnected": true, "Voltage": 12599, "Amperage": 0,
            "PowerTelemetryData": ["SystemPowerIn": 4499],
        ])
        for (index, current) in [0.09, 0.11, 0.09].enumerated() {
            let measured = current < 0.1 ? 0 : current
            let adapter = AdapterMetrics(
                adapterConnected: true, adapterVoltage: 20, adapterCurrent: measured, adapterPower: 20 * measured
            )
            let uptime = 100 + Double(index)
            battery.powerSampleTime = uptime
            dashboard.update(
                battery: battery, adapter: adapter, snapshot: snapshot, helperSampleTime: uptime,
                at: start.addingTimeInterval(Double(index)), uptime: uptime
            )
            let reading = dashboard.telemetry
            XCTAssertEqual(reading.powerSource, .acAdapter)
            XCTAssertEqual(reading.batteryWatts, 0)
            XCTAssertEqual(reading.batteryVolts, measured == 0 ? 12.599 : 12.6)
            XCTAssertEqual(reading.adapterVolts, measured == 0 ? nil : 20)
            XCTAssertEqual(reading.adapterAmps, measured == 0 ? nil : 0.11)
            XCTAssertEqual(reading.flow?.inputs.first?.watts, reading.adapterWatts)
        }
        XCTAssertEqual(dashboard.history.samples.map(\.macWatts), [4.499, 2.2, 4.499])
        XCTAssertEqual(dashboard.history.activities.map(\.activity), [.idle])
    }

    func testLogicalPowerCutRejectsEarlierHelperInputEvenWithCableAttached() {
        let dashboard = DashboardTelemetry()
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.externalConnected = true
        battery.hasPowerReading = true
        battery.batteryVoltage = 12
        var adapter = AdapterMetrics(adapterConnected: true, adapterVoltage: 20, adapterCurrent: 0.2, adapterPower: 4)
        func record(_ offset: Double, connected: Bool, helper: Double) {
            let snapshot = DashboardBatterySnapshot(properties: [
                "RawExternalConnected": true, "ExternalConnected": connected,
                "Voltage": 12000, "Amperage": Int(battery.batteryCurrent * 1000),
                "PowerTelemetryData": ["SystemPowerIn": 4100],
            ])
            let uptime = 100 + offset
            battery.powerSampleTime = uptime
            dashboard.update(
                battery: battery, adapter: adapter, snapshot: snapshot, helperSampleTime: helper,
                at: start.addingTimeInterval(offset), uptime: uptime
            )
        }

        record(0, connected: true, helper: 100)
        XCTAssertEqual(dashboard.telemetry.macWatts, 4)
        record(1, connected: false, helper: 100)
        XCTAssertEqual(dashboard.telemetry.adapterConnected, true)
        XCTAssertNil(dashboard.telemetry.adapterVolts)
        XCTAssertNil(dashboard.telemetry.adapterAmps)
        XCTAssertNil(dashboard.telemetry.adapterWatts)
        XCTAssertNil(dashboard.telemetry.flow)

        adapter.adapterCurrent = 0
        adapter.adapterPower = 0
        battery.batteryCurrent = -1
        battery.batteryPower = -12
        record(2, connected: false, helper: 102)
        XCTAssertEqual(dashboard.telemetry.adapterWatts, 0)
        XCTAssertEqual(dashboard.telemetry.macWatts, 12)
        record(6, connected: false, helper: 102)
        XCTAssertNil(dashboard.telemetry.adapterWatts)
        XCTAssertNil(dashboard.telemetry.flow)
        XCTAssertEqual(dashboard.history.samples.map(\.powerSource), [.acAdapter, nil, .battery, nil])
        XCTAssertEqual(dashboard.history.samples.map(\.macWatts), [4, nil, 12, nil])
    }

    func testReplacementCannotCreateBatteryAssistanceFromCachedCurrent() {
        let dashboard = DashboardTelemetry()
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.externalConnected = true
        battery.hasPowerReading = true
        battery.batteryVoltage = 12
        battery.osBatteryCurrent = -1
        let snapshot = DashboardBatterySnapshot(properties: [
            "ExternalConnected": true, "Voltage": 12000, "PowerTelemetryData": ["SystemPowerIn": 4100],
        ])
        for (index, current) in [0.2, 0, 0.2].enumerated() {
            let adapter = AdapterMetrics(
                adapterConnected: true, adapterVoltage: 20, adapterCurrent: current, adapterPower: 20 * current
            )
            let uptime = 100 + Double(index)
            battery.powerSampleTime = uptime
            dashboard.update(
                battery: battery, adapter: adapter, snapshot: snapshot, helperSampleTime: uptime,
                at: start.addingTimeInterval(Double(index)), uptime: uptime
            )
        }

        XCTAssertEqual(dashboard.history.samples.map(\.batteryWatts), [0, 0, 0])
        XCTAssertEqual(dashboard.history.samples.map(\.macWatts), [4, nil, 4])
        XCTAssertEqual(dashboard.history.samples.map(\.powerSource), [.acAdapter, nil, .acAdapter])

        let measured = DashboardBatterySnapshot(properties: [
            "ExternalConnected": true, "Voltage": 12000, "Amperage": -1000,
            "PowerTelemetryData": ["SystemPowerIn": 4100],
        ])
        let assisted = PowerTelemetry(
            battery: battery, adapter: AdapterMetrics(adapterConnected: true, adapterVoltage: 20), snapshot: measured
        )
        XCTAssertEqual(assisted.powerSource, .both)
        XCTAssertEqual(assisted.macWatts, 16.1)
    }

    func testFallbackRequiresValidBalanceAndNeverReplacesBatteryDischarge() {
        var battery = BatteryMetrics()
        battery.hasPowerReading = true
        battery.batteryVoltage = 12
        let adapter = AdapterMetrics(adapterConnected: true, adapterVoltage: 20)
        let snapshot = DashboardBatterySnapshot(properties: [
            "ExternalConnected": true, "Voltage": 12500, "Amperage": 0,
            "PowerTelemetryData": ["SystemPowerIn": 4100],
        ])
        func reading() -> PowerTelemetry {
            PowerTelemetry(battery: battery, adapter: adapter, snapshot: snapshot)
        }

        battery.batteryCurrent = -1
        battery.batteryPower = -12
        XCTAssertEqual(reading().powerSource, .battery)
        XCTAssertEqual(reading().adapterWatts, 0)
        XCTAssertEqual(reading().macWatts, 12)
        battery.batteryCurrent = 0
        battery.batteryPower = 0
        battery.outputPorts = [.init(portIndex: 1, powerWatts: 5)]
        XCTAssertNil(reading().flow)
        battery.outputPorts = [.init(portIndex: 1, powerWatts: 2), .init(portIndex: 1, powerWatts: 2)]
        XCTAssertNil(reading().flow)
        let cut = DashboardBatterySnapshot(properties: [
            "ExternalConnected": false, "RawExternalConnected": true, "Voltage": 12500, "Amperage": 0,
            "PowerTelemetryData": ["SystemPowerIn": 4100],
        ])
        battery.outputPorts = []
        let disconnected = PowerTelemetry(battery: battery, adapter: adapter, snapshot: cut)
        XCTAssertNil(disconnected.flow)
        XCTAssertEqual(disconnected.adapterWatts, 0)
        battery.hasPowerReading = false
        let offline = PowerTelemetry(battery: battery, adapter: adapter, snapshot: cut)
        XCTAssertNil(offline.adapterWatts)
        XCTAssertNil(offline.flow)
    }

    func testInputSensorPairCanReplaceMissingWattsButNotZeroOrInvalidInput() {
        let dashboard = DashboardTelemetry()
        var battery = BatteryMetrics()
        battery.externalConnected = true
        battery.hasPowerSourceData = true
        for (index, input) in [4200, nil, 4100, 0, nil, -1].enumerated() {
            var values = ["SystemLoad": 6000, "SystemVoltageIn": 20000, "SystemCurrentIn": 200]
            values["SystemPowerIn"] = input
            if index == 4 { values["SystemCurrentIn"] = nil }
            let snapshot = DashboardBatterySnapshot(properties: [
                "ExternalConnected": true, "Voltage": 12000, "Amperage": 0, "PowerTelemetryData": values,
            ])
            let uptime = 100 + Double(index)
            battery.powerSampleTime = uptime
            dashboard.update(
                battery: battery, adapter: AdapterMetrics(), snapshot: snapshot,
                at: start.addingTimeInterval(Double(index)), uptime: uptime
            )
            if index == 1 {
                XCTAssertEqual(dashboard.telemetry.adapterVolts, 20)
                XCTAssertEqual(dashboard.telemetry.adapterAmps, 0.2)
            }
        }
        XCTAssertEqual(dashboard.history.samples.map(\.adapterWatts), [4.2, 4, 4.1, 0, nil, nil])
        XCTAssertEqual(dashboard.history.samples.map(\.macWatts), [4.2, 4, 4.1, nil, nil, nil])
    }

    func testReaderAndOSExpiryAreBoundedByTheirOwnClocks() {
        let dashboard = DashboardTelemetry()
        var battery = BatteryMetrics()
        battery.hasPowerReading = true
        battery.powerSampleTime = 100
        battery.batteryVoltage = 12
        let adapter = AdapterMetrics(adapterConnected: true, adapterVoltage: 20, adapterCurrent: 0.2, adapterPower: 4)
        let snapshot = DashboardBatterySnapshot(properties: [
            "ExternalConnected": true, "Voltage": 12000, "Amperage": 0,
            "PowerTelemetryData": ["SystemPowerIn": 4500],
        ])
        for age in [2.9, 3.1, 4, 4.9, 5.1] {
            dashboard.update(
                battery: battery, adapter: adapter, snapshot: snapshot, helperSampleTime: 100,
                at: start.addingTimeInterval(age), uptime: 100 + age
            )
        }
        XCTAssertEqual(dashboard.history.samples.map(\.macWatts), [4, 4, 4.5, 4.5])
        XCTAssertNil(dashboard.telemetry.flow)
    }

    func testFreshIOKitDoesNotRefreshHelperValuesAfterWake() {
        let dashboard = DashboardTelemetry()
        var battery = BatteryMetrics()
        battery.hasPowerReading = true
        battery.batteryVoltage = 12
        battery.batteryCurrent = 1
        battery.batteryPower = 12
        let adapter = AdapterMetrics(adapterConnected: true, adapterVoltage: 20, adapterCurrent: 1, adapterPower: 20)
        let snapshot = DashboardBatterySnapshot(properties: [
            "Voltage": 12000, "Amperage": 0, "PowerTelemetryData": ["SystemPowerIn": 6000],
        ])
        func record(_ seconds: Double, uptime: Double, helper: Double?) {
            battery.powerSampleTime = uptime
            dashboard.update(
                battery: battery, adapter: adapter, snapshot: snapshot, helperSampleTime: helper,
                at: start.addingTimeInterval(seconds), uptime: uptime
            )
        }

        record(0, uptime: 100, helper: 100)
        record(2, uptime: 102, helper: 102)
        record(6, uptime: 106, helper: 102)
        record(7, uptime: 107, helper: 107)
        record(100, uptime: 108, helper: nil)
        record(101, uptime: 109, helper: 110)
        XCTAssertEqual(dashboard.history.samples.map(\.adapterWatts), [20, 20, 6, 20, 6, 6])
        XCTAssertEqual(dashboard.history.samples.map(\.batteryWatts), [12, 12, 0, 12, 0, 0])
        XCTAssertNil(dashboard.telemetry.adapterVolts)
    }

    func testConfirmedDisconnectRejectsRetainedInputAndPreservesBatteryDuration() {
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        let unplugged = DashboardBatterySnapshot(properties: [
            "ExternalConnected": false, "RawExternalConnected": false, "Voltage": 12000, "Amperage": -500,
            "PowerTelemetryData": ["SystemPowerIn": 4000],
        ])
        let reading = PowerTelemetry(battery: battery, adapter: AdapterMetrics(), snapshot: unplugged)
        XCTAssertEqual(reading.adapterWatts, 0)
        XCTAssertEqual(reading.macWatts, 6)
        XCTAssertEqual(reading.powerSource, .battery)
        let unmeasured = PowerTelemetry(battery: battery, adapter: AdapterMetrics())
        XCTAssertNil(unmeasured.adapterWatts)
        XCTAssertEqual(unmeasured.powerSource, .battery)
        var history = PowerHistory()
        history.record(reading, at: start)
        history.record(unmeasured, at: start.addingTimeInterval(10))
        XCTAssertEqual(history.activities.map(\.powerSource), [.battery])
        XCTAssertEqual(history.activities.first?.end, start.addingTimeInterval(10))
    }

    func testOfflineChargingFlagAndHistoryUseCurrentEvidence() {
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.externalConnected = true
        battery.isCharging = true
        battery.hasPowerReading = true
        battery.batteryVoltage = 12
        battery.batteryCurrent = 1
        battery.batteryPower = 12
        let adapter = AdapterMetrics(adapterConnected: true, adapterVoltage: 20, adapterCurrent: 1, adapterPower: 20)
        XCTAssertEqual(PowerTelemetry(battery: battery, adapter: adapter).isCharging, true)
        battery.hasPowerReading = false
        for (amperage, activity) in [(0, PowerHistory.Activity.idle), (-500, .discharging)] {
            let snapshot = DashboardBatterySnapshot(properties: [
                "IsCharging": false, "Voltage": 12000, "Amperage": amperage,
            ])
            let reading = PowerTelemetry(battery: battery, adapter: adapter, snapshot: snapshot)
            XCTAssertEqual(reading.isCharging, false)
            XCTAssertEqual(PowerHistory.Activity(reading), activity)
        }
        let stopped = DashboardBatterySnapshot(properties: ["IsCharging": false])
        let unknownPower = PowerTelemetry(battery: battery, adapter: adapter, snapshot: stopped)
        XCTAssertEqual(unknownPower.isCharging, false)
        XCTAssertEqual(PowerHistory.Activity(unknownPower), .unavailable)
    }

    func testPartialInternalBatteryInfoBreaksChargeHistoryAndPreservesMeasuredZero() {
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.batteryPercentage = 99
        var history = PowerHistory()
        for (offset, percent) in [61, nil, 59, 0].enumerated() {
            var info: [String: Any] = [kIOPSIsChargingKey: false]
            info[kIOPSCurrentCapacityKey] = percent
            let snapshot = DashboardBatterySnapshot(properties: [:], powerInfo: info)
            let reading = PowerTelemetry(battery: battery, adapter: AdapterMetrics(), snapshot: snapshot)
            history.record(reading, at: start.addingTimeInterval(Double(offset)))
        }
        XCTAssertEqual(history.samples.map(\.chargePercent), [61, nil, 59, 0])
        battery.batteryPercentage = 0
        XCTAssertNil(PowerTelemetry(battery: battery, adapter: AdapterMetrics()).chargePercent)
    }

    func testStaleAndFutureCacheEntriesLeaveGaps() {
        let dashboard = DashboardTelemetry()
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.powerSampleTime = 100
        battery.batteryPercentage = 61
        for offset in [-1, 0, 2, 6] {
            dashboard.update(
                battery: battery, adapter: AdapterMetrics(), at: start.addingTimeInterval(Double(offset)),
                uptime: 100 + Double(offset)
            )
        }
        XCTAssertEqual(dashboard.history.samples.map(\.chargePercent), [61, 61])
        XCTAssertNil(dashboard.telemetry.chargePercent)
    }

    private func emit(
        _ percentage: Int, to dashboard: DashboardTelemetry, after offset: TimeInterval, visible: Bool = false
    ) {
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.batteryPercentage = percentage
        battery.powerSampleTime = 100 + offset
        dashboard.receive(
            battery: battery, adapter: AdapterMetrics(), helperSampleTime: nil, dashboardVisible: visible,
            at: start.addingTimeInterval(offset), uptime: 100 + offset
        )
    }

    func testHistoryUsesTheSameStreamBeforeDuringAndAfterOpeningDashboard() {
        let dashboard = DashboardTelemetry()
        emit(75, to: dashboard, after: 0)
        emit(74, to: dashboard, after: 4)
        XCTAssertEqual(dashboard.telemetry.chargePercent, 74)
        XCTAssertEqual(dashboard.history.samples.map(\.chargePercent), [75])
        emit(73, to: dashboard, after: 10)
        emit(72, to: dashboard, after: 11, visible: true)
        emit(72, to: dashboard, after: 11.1, visible: true)
        emit(71, to: dashboard, after: 12, visible: true)
        emit(70, to: dashboard, after: 22)
        XCTAssertEqual(dashboard.history.samples.map(\.chargePercent), [75, 73, 72, 71, 70])
        XCTAssertEqual(Set(dashboard.history.samples.map(\.sessionID)).count, 1)
    }

    func testBackgroundCoalescingKeepsPortMeasurementGaps() {
        let dashboard = DashboardTelemetry()
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.batteryPercentage = 72
        for offset in stride(from: 0.0, through: 10, by: 2) {
            battery.powerSampleTime = 100 + offset
            battery.outputPorts = offset == 0 || offset == 10 ? [.init(portIndex: 1, powerWatts: 4)] : []
            dashboard.receive(
                battery: battery, adapter: AdapterMetrics(), helperSampleTime: nil, dashboardVisible: false,
                at: start.addingTimeInterval(offset), uptime: 100 + offset
            )
        }
        let ports = HistorySeries(
            samples: dashboard.history.samples, metric: .ports, minutes: 60, now: start.addingTimeInterval(10)
        )
        XCTAssertEqual(ports.points.map(\.value), [4, 4])
        XCTAssertNil(ports.point(at: start.addingTimeInterval(5)))
        XCTAssertEqual(dashboard.history.samples.map(\.outputWatts), [4, nil, 4])
    }

    func testSleepKeepsLastObservedValueAndStartsANewSessionAtWake() {
        let dashboard = DashboardTelemetry()
        emit(80, to: dashboard, after: 0)
        emit(79, to: dashboard, after: 4)
        dashboard.prepareForSleep()
        emit(78, to: dashboard, after: 5)
        XCTAssertNil(dashboard.telemetry.chargePercent)
        dashboard.resumeAfterWake(now: start.addingTimeInterval(6))
        emit(77, to: dashboard, after: 7)
        XCTAssertEqual(dashboard.history.samples.map(\.chargePercent), [80, 79, 77])
        XCTAssertEqual(dashboard.history.activities.count, 2)
        dashboard.resumeAfterWake(now: start.addingTimeInterval(86408))
        XCTAssertTrue(dashboard.history.samples.isEmpty)
    }

    private func historyDirectory() -> URL {
        let root = ProcessInfo.processInfo.environment["STASIS_TEST_HISTORY_DIRECTORY"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: ".local-build/history-tests/storage")
        let directory = root.appending(path: UUID().uuidString)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }
        return directory
    }

    func testQuitDuringRestoreMergesAndCheckpointsExistingAndLiveReadings() async throws {
        let directory = historyDirectory()
        let first = DashboardTelemetry(store: PowerHistoryStore(directory: directory))
        emit(62, to: first, after: 0)
        await first.flush(now: start)
        let reopened = DashboardTelemetry(store: PowerHistoryStore(directory: directory))
        let date = start.addingTimeInterval(10)
        emit(61, to: reopened, after: 10)
        let restoring = Task { await reopened.restoreHistory(now: date) }
        let quitting = Task { await reopened.flush(now: date) }
        await restoring.value
        await quitting.value
        let saved = try await PowerHistoryStore(directory: directory).load(now: date)
        XCTAssertEqual(saved.map(\.chargePercent), [62, 61])
    }

    func testFlushRestoresHistoryWithoutShowingOldReadingsAsLive() async {
        let directory = historyDirectory()
        let first = DashboardTelemetry(store: PowerHistoryStore(directory: directory))
        await first.restoreHistory(now: start)
        emit(45, to: first, after: 0)
        emit(44, to: first, after: 2)
        await first.flush(now: start.addingTimeInterval(2))
        XCTAssertNil(first.historyError)

        let reopened = DashboardTelemetry(store: PowerHistoryStore(directory: directory))
        await reopened.restoreHistory(now: start.addingTimeInterval(4))
        XCTAssertNil(reopened.historyError)
        XCTAssertNil(reopened.telemetry.chargePercent)
        XCTAssertEqual(reopened.history.samples.map(\.chargePercent), [45, 44])
        let hour = HistorySeries(
            samples: reopened.history.samples, metric: .charge, minutes: 60, now: start.addingTimeInterval(4)
        )
        XCTAssertEqual(hour.points.map(\.value), [45, 44])
        emit(43, to: reopened, after: 5)
        XCTAssertEqual(reopened.history.activities.count, 2)
    }

    func testHistoryRetainsReopenGapsSleepAndClockCorrections() {
        var history = PowerHistory()
        let reading = PowerTelemetry(battery: BatteryMetrics(), adapter: AdapterMetrics())
        func record(_ offset: Double, uptime: Double) {
            history.record(reading, at: start.addingTimeInterval(offset), uptime: uptime)
        }
        record(0, uptime: 0)
        record(2, uptime: 2)
        history.endSession()
        record(3, uptime: 3)
        record(14, uptime: 4)
        record(45, uptime: 35)
        XCTAssertEqual(history.activities.count, 4)
        XCTAssertEqual(history.activities.first?.end, start.addingTimeInterval(2))
        record(30, uptime: 36)
        XCTAssertEqual(history.samples.last?.date, start.addingTimeInterval(30))
        XCTAssertEqual(history.samples.count, 5)
        record(86431, uptime: 86437)
        XCTAssertEqual(history.samples.count, 1)
    }
}
