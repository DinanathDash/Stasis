import Foundation
import IOKit.ps
import Observation

@MainActor
@Observable
final class DashboardTelemetry {
    static let shared = DashboardTelemetry()

    private(set) var telemetry = PowerTelemetry(battery: BatteryMetrics(), adapter: AdapterMetrics())
    private(set) var history = PowerHistory()
    @ObservationIgnored private var observer: UUID?

    func observe(_ service: BatteryService) async {
        guard !Task.isCancelled else { return }
        // A reopened window can start observing before the old task finishes cancellation.
        let identifier = UUID()
        observer = identifier
        history.endSession()
        defer {
            if observer == identifier {
                observer = nil
                history.endSession()
                telemetry = PowerTelemetry(battery: BatteryMetrics(), adapter: AdapterMetrics())
            }
        }

        while !Task.isCancelled && observer == identifier {
            update(
                battery: service.metrics, adapter: service.adapterMetrics, snapshot: service.metrics.powerSnapshot,
                helperSampleTime: service.helperSampleTime, at: Date(), uptime: ProcessInfo.processInfo.systemUptime
            )
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
        }
    }

    func update(
        battery: BatteryMetrics, adapter: AdapterMetrics, snapshot: DashboardBatterySnapshot? = nil,
        helperSampleTime: TimeInterval? = nil, at date: Date, uptime: TimeInterval
    ) {
        telemetry = PowerTelemetry.current(
            battery: battery, adapter: adapter, snapshot: snapshot, helperSampleTime: helperSampleTime, uptime: uptime
        )
        history.record(telemetry, at: date, uptime: uptime)
    }
}

extension PowerTelemetry {
    static func current(
        battery: BatteryMetrics, adapter: AdapterMetrics, snapshot: DashboardBatterySnapshot? = nil,
        helperSampleTime: TimeInterval?, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> PowerTelemetry {
        let readerFresh = battery.hasPowerReading && (helperSampleTime.map { (0..<4).contains(uptime - $0) } ?? false)
        if let sample = battery.powerSampleTime, (0...5).contains(uptime - sample) {
            var current = battery
            current.hasPowerReading = readerFresh
            return PowerTelemetry(battery: current, adapter: adapter, snapshot: snapshot ?? battery.powerSnapshot)
        }

        // After wake the reader can reply before IOKit. Keep only the independently timed fields.
        var current = BatteryMetrics()
        var input = AdapterMetrics()
        if readerFresh {
            current.hasPowerReading = true
            current.batteryVoltage = battery.batteryVoltage
            current.batteryCurrent = battery.batteryCurrent
            current.batteryPower = battery.batteryPower
            input.adapterVoltage = adapter.adapterVoltage
            input.adapterCurrent = adapter.adapterCurrent
            input.adapterPower = adapter.adapterPower
        }
        return PowerTelemetry(battery: current, adapter: input)
    }
}

nonisolated struct DashboardBatterySnapshot: Codable, Equatable, Sendable {
    let checkedInternalBattery: Bool
    let chargePercent: Int?
    let volts: Double?
    let amps: Double?
    let inputWatts: Double?
    let inputVolts: Double?
    let inputAmps: Double?
    let connected: Bool?
    let externalPower: Bool?
    let temperatureCelsius: Double?
    let cycleCount: Int?
    let estimatedHealthPercent: Int?
    let isCharging: Bool?
    let minutesToEmpty: Int?
    let minutesToFull: Int?

    init(
        properties: [String: Any], powerInfo: [String: Any]? = nil,
        estimateSeconds: @autoclosure () -> TimeInterval? = nil
    ) {
        checkedInternalBattery = powerInfo != nil
        let powerInfo = powerInfo ?? [:]
        chargePercent = (powerInfo[kIOPSCurrentCapacityKey] as? Int).flatMap { (0...100).contains($0) ? $0 : nil }
        volts = [properties["Voltage"], powerInfo[kIOPSVoltageKey]]
            .compactMap { ($0 as? NSNumber)?.doubleValue }.first { (1000...50_000).contains($0) }.map { $0 / 1000 }
        amps = [properties["Amperage"], properties["InstantAmperage"], powerInfo[kIOPSCurrentKey]]
            .compactMap { $0 as? NSNumber }.map(BatteryReading.signedAmperage).first { abs($0) < 100 }
        let physical = properties["RawExternalConnected"] as? Bool
        let external = properties["ExternalConnected"] as? Bool
        let source = powerInfo[kIOPSPowerSourceStateKey] as? String
        let onAC: Bool? = source == kIOPSACPowerValue ? true : (source == kIOPSBatteryPowerValue ? false : nil)
        connected = physical == true ? true : external ?? physical ?? onAC
        let externalPower = external ?? onAC
        self.externalPower = externalPower
        let telemetry = properties["PowerTelemetryData"] as? [String: Any]
        // SystemPowerIn can be absent even when both input sensors are reported. A measured zero wins.
        if telemetry?["SystemPowerIn"] == nil, externalPower == true,
           let millivolts = (telemetry?["SystemVoltageIn"] as? NSNumber)?.doubleValue,
           let milliamps = (telemetry?["SystemCurrentIn"] as? NSNumber)?.doubleValue,
           (1000...50_000).contains(millivolts), (0...10_000).contains(milliamps) {
            inputVolts = millivolts / 1000
            inputAmps = milliamps / 1000
            inputWatts = millivolts * milliamps / 1_000_000
        } else {
            inputVolts = nil
            inputAmps = nil
            inputWatts = (telemetry?["SystemPowerIn"] as? NSNumber).flatMap {
                // A cable can stay attached during a deliberate cut. The registry may retain pre-cut input.
                guard (0...500_000).contains($0.doubleValue), externalPower != false || $0.doubleValue == 0 else {
                    return nil
                }
                return $0.doubleValue / 1000
            }
        }
        isCharging = powerInfo[kIOPSIsChargingKey] as? Bool ?? properties["IsCharging"] as? Bool
        let nested = properties["BatteryData"] as? [String: Any] ?? [:]
        minutesToFull = [powerInfo[kIOPSTimeToFullChargeKey], properties["AvgTimeToFull"], nested["AvgTimeToFull"]]
            .compactMap { $0 as? Int }.first { (1...2880).contains($0) }
        let minutes = [powerInfo[kIOPSTimeToEmptyKey], properties["TimeRemaining"],
                       properties["AvgTimeToEmpty"], nested["AvgTimeToEmpty"]]
            .compactMap { $0 as? Int }.first { (1...2880).contains($0) }
        if connected != false || isCharging == true {
            minutesToEmpty = nil
        } else if let minutes {
            minutesToEmpty = minutes
        } else if let seconds = estimateSeconds(), seconds > 0, seconds <= 2880 * 60 {
            minutesToEmpty = Int((seconds / 60).rounded(.up))
        } else {
            minutesToEmpty = nil
        }
        temperatureCelsius = (properties["Temperature"] as? Int).flatMap {
            (1...10_000).contains($0) ? Double($0) / 100 : nil
        }
        cycleCount = (properties["CycleCount"] as? Int).flatMap { (0..<65535).contains($0) ? $0 : nil }
        estimatedHealthPercent = BatteryReading.estimatedHealth(from: properties)
    }
}

struct PowerTelemetry {
    enum HealthSource: Equatable {
        case reported, estimated
    }

    var healthSource: HealthSource? {
        if reportedHealthPercent != nil { return .reported }
        return estimatedHealthPercent != nil ? .estimated : nil
    }

    var powerSource: PowerSource? {
        if adapterConnected == false, isCharging != true { return .battery }
        guard let adapterWatts else { return nil }
        if adapterWatts > 0 {
            guard let batteryWatts else { return nil }
            return batteryWatts < 0 ? .both : .acAdapter
        }
        if let batteryWatts, batteryWatts < 0 { return .battery }
        return nil
    }

    let hasHelperReading: Bool
    let chargePercent: Int?
    let hardwarePercent: Int?
    let reportedHealthPercent: Int?
    let estimatedHealthPercent: Int?
    var healthPercent: Int? { reportedHealthPercent ?? estimatedHealthPercent }
    let cycleCount: Int?
    let currentCapacityMAh: Int?
    let fullCapacityMAh: Int?
    let isCharging: Bool?
    let minutesRemaining: Int?
    let temperatureCelsius: Double?
    let batteryVolts: Double?
    let batteryAmps: Double?
    let batteryWatts: Double?
    let adapterConnected: Bool?
    let adapterRatedWatts: Int?
    let adapterVolts: Double?
    let adapterAmps: Double?
    let adapterWatts: Double?
    let outputPorts: [OutputPortPower]?
    let outputWatts: Double?
    let flow: DashboardPowerFlow?
    var macWatts: Double? { flow?.mac }

    init(battery: BatteryMetrics, adapter: AdapterMetrics, snapshot: DashboardBatterySnapshot? = nil) {
        // The service can return a different power source or substitute zero for a missing capacity key.
        if let snapshot, snapshot.checkedInternalBattery {
            chargePercent = snapshot.chargePercent
        } else {
            chargePercent = battery.hasPowerSourceData && (1...100).contains(battery.batteryPercentage)
                ? battery.batteryPercentage : nil
        }
        currentCapacityMAh = battery.currentCapacity > 0 ? battery.currentCapacity : nil
        fullCapacityMAh = battery.maxCapacity > 0 ? battery.maxCapacity : nil
        // The service substitutes the displayed percentage if raw capacity is missing.
        if let currentCapacityMAh, let fullCapacityMAh, currentCapacityMAh <= fullCapacityMAh {
            hardwarePercent = Int(Double(currentCapacityMAh) * 100 / Double(fullCapacityMAh))
        } else {
            hardwarePercent = nil
        }

        // IOKitService also uses 100 for unavailable raw health and 0 for missing cycles.
        reportedHealthPercent = battery.calibratedBatteryHealth.flatMap { (1...100).contains($0) ? $0 : nil }
        estimatedHealthPercent = snapshot?.estimatedHealthPercent
            ?? ((1..<100).contains(battery.rawBatteryHealth) ? battery.rawBatteryHealth : nil)
        cycleCount = snapshot?.cycleCount ?? ((1..<65535).contains(battery.cycleCount) ? battery.cycleCount : nil)
        temperatureCelsius = snapshot?.temperatureCelsius
            ?? (battery.batteryTemperature > 0 && battery.batteryTemperature <= 100 ? battery.batteryTemperature : nil)

        // The service only reports ports drawing at least 2 W. Smaller exports remain in the residual.
        var indices = Set<Int>()
        let ports = battery.outputPorts.filter {
            $0.portIndex >= 0 && $0.powerWatts.isFinite && $0.powerWatts > 0 && indices.insert($0.portIndex).inserted
        }
        outputPorts = ports.isEmpty ? nil : ports
        let complete = ports.count == battery.outputPorts.count
        outputWatts = complete ? outputPorts?.reduce(0) { $0 + $1.powerWatts } : nil
        // The registry can report a power cut before the service invalidates its last helper pair.
        let powerCut = snapshot?.externalPower == false || snapshot?.connected == false
        let validBattery = battery.hasPowerReading && battery.batteryVoltage.isFinite && battery.batteryVoltage > 0
            && battery.batteryCurrent.isFinite && battery.batteryPower.isFinite
            && (!powerCut || battery.batteryPower <= 0)
        let validAdapter = battery.hasPowerReading && adapter.adapterVoltage.isFinite && adapter.adapterVoltage >= 0
            && adapter.adapterCurrent.isFinite && adapter.adapterCurrent >= 0
            && adapter.adapterPower.isFinite && adapter.adapterPower >= 0
            && (!powerCut || adapter.adapterPower == 0)
        hasHelperReading = validBattery && validAdapter

        let cablePresent = adapter.adapterConnected || battery.externalConnected || (snapshot?.inputWatts ?? 0) > 0
        if let connected = snapshot?.connected {
            adapterConnected = connected
        } else if cablePresent || (validAdapter && adapter.adapterPower > 0) {
            adapterConnected = true
        } else {
            adapterConnected = snapshot == nil && battery.hasPowerSourceData ? false : nil
        }
        adapterRatedWatts = adapterConnected == true && adapter.adapterCapacityWatts > 0 ? adapter.adapterCapacityWatts : nil

        let systemAmps = snapshot?.amps ?? battery.osBatteryCurrent.flatMap { abs($0) < 100 ? $0 : nil }
        let systemBattery = snapshot?.volts.flatMap { voltage in systemAmps.map { voltage * $0 } }
        let disconnected = snapshot?.connected == false
        let systemInput = disconnected ? 0 : snapshot?.inputWatts
        let primaryInput = validAdapter && !disconnected ? adapter.adapterPower : systemInput
        let primaryBattery = validBattery ? battery.batteryPower : systemBattery
        func balance(input: Double?, battery: Double?) -> DashboardPowerFlow? {
            guard complete, let input, let battery else { return nil }
            return DashboardPowerFlow(adapter: input, battery: battery, ports: ports.map(\.powerWatts))
        }

        // The helper rounds adapter currents below 0.1 A to zero. A zero input can still be
        // correct during discharge. Only replace an impossible balance, as a complete pair.
        let primary = balance(input: primaryInput, battery: primaryBattery)
        let fallback: DashboardPowerFlow?
        if primary == nil, battery.hasPowerReading, snapshot?.amps != nil, let systemInput, systemInput > 0 {
            fallback = balance(input: systemInput, battery: systemBattery)
        } else {
            fallback = nil
        }
        flow = primary ?? fallback
        let useHelperBattery = validBattery && fallback == nil
        let useHelperAdapter = validAdapter && fallback == nil && !disconnected
        batteryVolts = useHelperBattery ? battery.batteryVoltage : snapshot?.volts
        batteryAmps = useHelperBattery ? battery.batteryCurrent : systemAmps
        batteryWatts = useHelperBattery ? battery.batteryPower : systemBattery
        adapterVolts = useHelperAdapter ? adapter.adapterVoltage : snapshot?.inputVolts
        adapterAmps = useHelperAdapter ? adapter.adapterCurrent : snapshot?.inputAmps
        adapterWatts = useHelperAdapter ? adapter.adapterPower : systemInput

        let cachedCharging = battery.hasPowerSourceData ? battery.isCharging : nil
        let fallbackCharging = snapshot?.checkedInternalBattery == true ? nil : cachedCharging
        isCharging = batteryWatts.map { $0 > 0 } ?? snapshot?.isCharging
            ?? (adapterConnected == false ? false : fallbackCharging)
        if let isCharging, let snapshot, snapshot.isCharging == nil || snapshot.isCharging == isCharging {
            if isCharging, adapterConnected == true {
                minutesRemaining = snapshot.minutesToFull
            } else if !isCharging, adapterConnected == false, (batteryWatts ?? 0) <= 0, (adapterWatts ?? 0) == 0 {
                minutesRemaining = snapshot.minutesToEmpty
            } else {
                minutesRemaining = nil
            }
        } else {
            minutesRemaining = nil
        }
    }
}
