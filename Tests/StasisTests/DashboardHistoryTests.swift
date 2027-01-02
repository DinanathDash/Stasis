import IOKit.ps
import XCTest
@testable import Stasis

@MainActor
final class DashboardHistoryTests: XCTestCase {
    private var now: Date { Date(timeIntervalSinceReferenceDate: 700_000_000) }

    private func reading(charge: Int?, adapterWatts: Double = 0, batteryWatts: Double = -4) -> PowerTelemetry {
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = charge != nil
        battery.batteryPercentage = charge ?? 0
        battery.hasPowerReading = true
        battery.batteryVoltage = 12
        battery.batteryCurrent = batteryWatts / 12
        battery.batteryPower = batteryWatts
        let adapter = AdapterMetrics(
            adapterConnected: true, adapterVoltage: 20,
            adapterCurrent: adapterWatts / 20, adapterPower: adapterWatts
        )
        return PowerTelemetry(battery: battery, adapter: adapter)
    }

    func testTimeToFullRequiresConfirmedFullTargetAndCharging() {
        var battery = BatteryMetrics()
        battery.batteryPercentage = 66
        battery.hasPowerSourceData = true
        battery.isCharging = true
        let snapshot = DashboardBatterySnapshot(properties: ["AvgTimeToFull": 74, "IsCharging": true])
        let adapter = AdapterMetrics(adapterConnected: true)
        let charging = PowerTelemetry(battery: battery, adapter: adapter, snapshot: snapshot)
        XCTAssertEqual(charging.dashboardMinutes(target: nil), 74)
        XCTAssertEqual(charging.dashboardMinutes(target: 100), 74)
        XCTAssertNil(charging.dashboardMinutes(target: 80))
        battery.isCharging = false
        let pluggedIn = PowerTelemetry(
            battery: battery, adapter: adapter,
            snapshot: DashboardBatterySnapshot(properties: ["AvgTimeToFull": 74, "IsCharging": false])
        )
        XCTAssertNil(pluggedIn.dashboardMinutes(target: 100))
        let unplugged = DashboardBatterySnapshot(properties: ["ExternalConnected": false, "TimeRemaining": 115, "IsCharging": false])
        let draining = PowerTelemetry(battery: battery, adapter: AdapterMetrics(), snapshot: unplugged)
        XCTAssertEqual(draining.dashboardMinutes(target: nil), 115)
    }

    func testBatteryAssistanceDoesNotLookLikeAdapterOnlyOrDisconnectedPower() {
        XCTAssertEqual(reading(charge: 50, adapterWatts: 10).dashboardSource, String(localized: "Battery & Power Adapter"))
        XCTAssertEqual(reading(charge: 50, adapterWatts: 10, batteryWatts: 1).dashboardSource, String(localized: "Power Adapter"))
        XCTAssertEqual(reading(charge: 50).dashboardSource, String(localized: "Battery"))
        let unknown = PowerTelemetry(battery: BatteryMetrics(), adapter: AdapterMetrics())
        XCTAssertNil(unknown.dashboardSource)
    }

    func testMissingAndExpiredValuesLeaveChartEmpty() {
        var history = PowerHistory()
        history.record(reading(charge: 50), at: now.addingTimeInterval(-3600))
        history.record(reading(charge: nil), at: now)
        let chart = HistorySeries(samples: history.samples, metric: .charge, minutes: 15, now: now)
        XCTAssertTrue(chart.points.isEmpty)
        XCTAssertNil(chart.point(at: now))
        XCTAssertNil(chart.sourceDurations())
    }

    func testMissingPercentageBreaksTheLineButMeasuredZeroIsKept() {
        var history = PowerHistory()
        history.record(reading(charge: 2), at: now.addingTimeInterval(-30))
        history.record(reading(charge: nil), at: now.addingTimeInterval(-20))
        history.record(reading(charge: 1), at: now.addingTimeInterval(-10))
        let beforeZero = HistorySeries(samples: history.samples, metric: .charge, minutes: 15, now: now)
        XCTAssertEqual(beforeZero.minimum, 1)
        XCTAssertNil(beforeZero.sample(at: now.addingTimeInterval(-20)))
        let snapshot = DashboardBatterySnapshot(properties: [:], powerInfo: [kIOPSCurrentCapacityKey: 0])
        history.record(PowerTelemetry(battery: BatteryMetrics(), adapter: AdapterMetrics(), snapshot: snapshot), at: now)
        let emptyBattery = HistorySeries(samples: history.samples, metric: .charge, minutes: 15, now: now)
        XCTAssertEqual(emptyBattery.minimum, 0)
        XCTAssertEqual(emptyBattery.sample(at: now)?.chargePercent, 0)
    }

    func testChartBreaksAtMissingReadingsAndSessionChanges() {
        var history = PowerHistory()
        for (offset, charge) in [(-120, 55), (-110, nil), (-100, 54), (-10, 52), (0, 51)] {
            history.record(reading(charge: charge), at: now.addingTimeInterval(Double(offset)))
        }
        let chart = HistorySeries(samples: history.samples, metric: .charge, minutes: 15, now: now)
        XCTAssertEqual(chart.points.map(\.segment), [1, 2, 3, 3])
        XCTAssertEqual(chart.points.map(\.isolated), [true, true, false, false])
        XCTAssertNil(chart.point(at: now.addingTimeInterval(-110)))
        XCTAssertNil(chart.point(at: now.addingTimeInterval(-60)))
        XCTAssertEqual(chart.point(at: now.addingTimeInterval(-8))?.value, 52)
        XCTAssertEqual(chart.point(at: now)?.value, 51)
        let previous = chart.step(from: now, forward: false)
        XCTAssertEqual(previous, now.addingTimeInterval(-10))
        XCTAssertEqual(chart.step(from: previous, forward: false), now.addingTimeInterval(-100))
        XCTAssertEqual(chart.step(from: previous, forward: true), now)
    }

    func testCursorAndKeyboardReadOnlyValuesFromTheSameSample() throws {
        var history = PowerHistory()
        history.record(reading(charge: 50, adapterWatts: 10), at: now.addingTimeInterval(-20))
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.batteryPercentage = 51
        battery.batteryTemperature = 34.2
        let middle = now.addingTimeInterval(-10)
        history.record(PowerTelemetry(battery: battery, adapter: AdapterMetrics()), at: middle)
        history.record(reading(charge: 52, adapterWatts: 30, batteryWatts: 15), at: now)

        let chart = HistorySeries(samples: history.samples, metric: .charge, minutes: 15, now: now)
        let selected = try XCTUnwrap(chart.sample(at: middle.addingTimeInterval(1)))
        XCTAssertEqual(selected.date, middle)
        XCTAssertEqual(selected.chargePercent, 51)
        XCTAssertEqual(selected.temperatureCelsius, 34.2)
        XCTAssertNil(selected.adapterWatts)
        XCTAssertNil(selected.batteryWatts)
        XCTAssertNil(selected.macWatts)
        let next = try XCTUnwrap(chart.sample(at: chart.step(from: middle, forward: true)))
        XCTAssertEqual(next.date, now)
        XCTAssertEqual(next.adapterWatts, 30)
        XCTAssertEqual(next.batteryWatts, 15)
        XCTAssertEqual(next.macWatts, 15)
        XCTAssertNil(next.temperatureCelsius)
        let power = HistorySeries(samples: history.samples, metric: .mac, minutes: 15, now: now)
        XCTAssertNil(power.sample(at: middle))
    }

    func testSmallMeasuredFlowsKeepTheirDirectionInHistory() {
        let draining = reading(charge: 50, adapterWatts: 10, batteryWatts: -0.36)
        XCTAssertEqual(draining.powerSource, .both)
        XCTAssertEqual(PowerHistory.Activity(draining), .discharging)
        XCTAssertTrue(draining.flow?.inputs.contains { $0.endpoint == .battery } == true)
        let charging = reading(charge: 50, adapterWatts: 10, batteryWatts: 0.36)
        XCTAssertEqual(PowerHistory.Activity(charging), .charging)
        XCTAssertTrue(charging.flow?.outputs.contains { $0.endpoint == .battery } == true)
        XCTAssertEqual(PowerHistory.Activity(reading(charge: 50, adapterWatts: 10, batteryWatts: 0)), .idle)
    }

    func testCalibrationTargetFollowsCurrentPhase() {
        XCTAssertEqual(DashboardView.chargeTarget(limit: 80, override: false, calibration: .discharging), 15)
        XCTAssertEqual(DashboardView.chargeTarget(limit: 80, override: false, calibration: .charging), 100)
        XCTAssertEqual(DashboardView.chargeTarget(limit: 80, override: false, calibration: .resting), 100)
        XCTAssertEqual(DashboardView.chargeTarget(limit: 80, override: false, calibration: .idle), 80)
        XCTAssertEqual(DashboardView.chargeTarget(limit: 80, override: true, calibration: .idle), 100)
    }

    func testHealthPreferenceKeepsReadingsAndExtremaOnOneSource() {
        var history = PowerHistory()
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.batteryPercentage = 50
        battery.rawBatteryHealth = 90
        history.record(PowerTelemetry(battery: battery, adapter: AdapterMetrics()), at: now.addingTimeInterval(-10))
        battery.calibratedBatteryHealth = 92
        history.record(PowerTelemetry(battery: battery, adapter: AdapterMetrics()), at: now)
        let health = HistorySeries(samples: history.samples, metric: .health, minutes: 15, now: now)
        let charge = HistorySeries(samples: history.samples, metric: .charge, minutes: 15, now: now)
        XCTAssertEqual(health.points.map(\.value), [92])
        XCTAssertEqual(health.minimum, 92)
        let raw = HistorySeries(samples: history.samples, metric: .health, minutes: 15, useRawHealth: true, now: now)
        XCTAssertEqual(raw.points.map(\.value), [90, 90])
        XCTAssertEqual(raw.maximum, 90)
        XCTAssertEqual(raw.point(at: now)?.value, 90)
        XCTAssertEqual(charge.points.map(\.segment), [1, 1])
    }

    func testDurationsClipToWindowAndExcludeGapsAndCutAdapterPower() throws {
        var history = PowerHistory()
        history.record(reading(charge: 54, adapterWatts: 10), at: now.addingTimeInterval(-910))
        history.record(reading(charge: 53, adapterWatts: 10), at: now.addingTimeInterval(-890))
        history.record(reading(charge: 52), at: now.addingTimeInterval(-15))
        history.record(reading(charge: 51), at: now)
        let chart = HistorySeries(samples: history.samples, metric: .charge, minutes: 15, now: now)
        let durations = try XCTUnwrap(chart.sourceDurations())
        XCTAssertEqual(durations.adapter, 10)
        XCTAssertEqual(durations.battery, 15)
        XCTAssertEqual(chart.maximum, 53)
        XCTAssertEqual(chart.minimum, 51)
    }

    func testChargingWithoutWattageCountsAsTimeOnAdapter() throws {
        var history = PowerHistory()
        history.record(reading(charge: 50), at: now.addingTimeInterval(-30))
        var battery = BatteryMetrics()
        battery.hasPowerSourceData = true
        battery.isCharging = true
        battery.batteryPercentage = 51
        let charging = PowerTelemetry(battery: battery, adapter: AdapterMetrics(adapterConnected: true))
        XCTAssertNil(charging.adapterWatts)
        history.record(charging, at: now.addingTimeInterval(-20))
        history.record(charging, at: now)
        let chart = HistorySeries(samples: history.samples, metric: .charge, minutes: 15, now: now)
        let durations = try XCTUnwrap(chart.sourceDurations())
        XCTAssertEqual(durations.adapter, 20)
        XCTAssertEqual(durations.battery, 10)
        XCTAssertFalse(durations.incomplete)
    }

    func testUnknownSourceShowsOnlyObservedLowerBounds() throws {
        var history = PowerHistory()
        history.record(reading(charge: 50), at: now.addingTimeInterval(-30))
        let pluggedIn = PowerTelemetry(battery: BatteryMetrics(), adapter: AdapterMetrics(adapterConnected: true))
        history.record(pluggedIn, at: now.addingTimeInterval(-20))
        history.record(pluggedIn, at: now)
        let chart = HistorySeries(samples: history.samples, metric: .charge, minutes: 15, now: now)
        let durations = try XCTUnwrap(chart.sourceDurations())
        XCTAssertTrue(durations.incomplete)
        XCTAssertNil(durations.formatted(durations.adapter))
        XCTAssertEqual(durations.battery, 10)
        XCTAssertTrue(try XCTUnwrap(durations.formatted(durations.battery)).hasPrefix("≥"))
    }

    func testBriefAssistanceStopsWhenWallPowerDropsToZero() throws {
        var history = PowerHistory()
        history.record(reading(charge: 54, adapterWatts: 6), at: now.addingTimeInterval(-10))
        history.record(reading(charge: 54), at: now.addingTimeInterval(-8))
        history.record(reading(charge: 53), at: now)
        let chart = HistorySeries(samples: history.samples, metric: .battery, minutes: 15, now: now)
        let durations = try XCTUnwrap(chart.sourceDurations())
        XCTAssertEqual(history.activities.map(\.powerSource), [.both, .battery])
        XCTAssertEqual(durations.adapter, 2)
        XCTAssertEqual(durations.battery, 8)
    }

    func testBatteryIdleTimeClipsToWindowAndExcludesGaps() {
        var history = PowerHistory()
        for offset in [-910, -890, -60, -40, 0] {
            let sample = reading(charge: 70, adapterWatts: 10, batteryWatts: offset == -40 ? -2 : 0)
            history.record(sample, at: now.addingTimeInterval(Double(offset)))
        }
        let chart = HistorySeries(samples: history.samples, metric: .charge, minutes: 15, now: now)
        XCTAssertEqual(chart.batteryStatistics().idle, 30)
        XCTAssertNil(chart.batteryStatistics().dischargePerHour)
    }

    func testAverageDischargeWeightsObservedTimeAndSkipsMissingDataAndTransitions() {
        var history = PowerHistory()
        for index in 0...10 {
            history.record(reading(charge: 80 - index / 3), at: now.addingTimeInterval(Double(index * 30 - 900)))
        }
        for index in 0...5 {
            history.record(reading(charge: 55 - index / 2), at: now.addingTimeInterval(Double(index * 30 - 400)))
        }
        history.record(reading(charge: nil), at: now.addingTimeInterval(-220))
        history.record(reading(charge: 50), at: now.addingTimeInterval(-200))
        history.record(reading(charge: 49, batteryWatts: 5), at: now.addingTimeInterval(-180))
        let chart = HistorySeries(samples: history.samples, metric: .battery, minutes: 15, now: now)
        XCTAssertEqual(chart.batteryStatistics().dischargePerHour, 40)
        XCTAssertEqual(chart.batteryStatistics().idle, 0)
    }

    func testStatisticsNeedObservedActivityAndSufficientDischarge() {
        var history = PowerHistory()
        let unknown = PowerTelemetry(battery: BatteryMetrics(), adapter: AdapterMetrics())
        history.record(unknown, at: now.addingTimeInterval(-500))
        history.record(unknown, at: now.addingTimeInterval(-490))
        let unavailable = HistorySeries(samples: history.samples, metric: .battery, minutes: 15, now: now)
        XCTAssertNil(unavailable.batteryStatistics().idle)
        XCTAssertNil(unavailable.batteryStatistics().dischargePerHour)

        history.record(reading(charge: 52), at: now.addingTimeInterval(-400))
        history.record(reading(charge: 51), at: now.addingTimeInterval(-390))
        let brief = HistorySeries(samples: history.samples, metric: .charge, minutes: 15, now: now)
        XCTAssertNil(brief.batteryStatistics().dischargePerHour)

        var flatHistory = PowerHistory()
        for offset in stride(from: -300, through: 0, by: 30) {
            flatHistory.record(reading(charge: 50), at: now.addingTimeInterval(Double(offset)))
        }
        let flat = HistorySeries(samples: flatHistory.samples, metric: .charge, minutes: 15, now: now)
        XCTAssertNil(flat.batteryStatistics().dischargePerHour)
    }

    func testDayViewRetainsBriefPowerExtremesAndSignedReadings() {
        var history = PowerHistory()
        for offset in 0...200 {
            let power: Double = offset == 10 ? -14 : offset == 11 ? 9 : 0
            let sample = reading(charge: 80, adapterWatts: 20, batteryWatts: power)
            history.record(sample, at: now.addingTimeInterval(Double(offset - 200) * 10))
        }
        let chart = HistorySeries(samples: history.samples, metric: .battery, minutes: 1440, now: now)
        XCTAssertLessThan(chart.points.count, history.samples.count)
        XCTAssertEqual(chart.points.map(\.value).min(), -14)
        XCTAssertEqual(chart.points.map(\.value).max(), 9)
        XCTAssertEqual(chart.peakDate, now.addingTimeInterval(-1890))
    }
}
