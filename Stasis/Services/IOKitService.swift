import Defaults
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import os.log
import smc_power

@MainActor
class IOKitService {
    private nonisolated(unsafe) var notificationPort: IONotificationPortRef?
    private nonisolated(unsafe) var interestNotification: io_object_t = 0
    private nonisolated(unsafe) var batteryService: io_service_t = 0

    private var continuation:
        AsyncStream<(BatteryMetrics, AdapterMetrics)>.Continuation?
    private nonisolated(unsafe) var refreshTask: Task<Void, Never>?
    private nonisolated(unsafe) var calibratedHealthTask: Task<Void, Never>?

    private let logger = StasisLog(category: "IOKitService")
    private var lastLoggedMetrics: (percent: Int, isCharging: Bool, timeRemaining: Int, connected: Bool, adapterWatts: Int, temp: Double)?
    private var lastLoggedMetricsTime: Date = .distantPast

    private func shouldLogMetrics(_ battery: BatteryMetrics, adapter: AdapterMetrics) -> Bool {
        let now = Date()
        guard let last = lastLoggedMetrics else {
            return true
        }
        if now.timeIntervalSince(lastLoggedMetricsTime) >= 60 {
            return true
        }
        if last.percent != battery.batteryPercentage ||
           last.isCharging != battery.isCharging ||
           last.timeRemaining != battery.timeRemaining ||
           last.connected != battery.externalConnected ||
           last.adapterWatts != adapter.adapterCapacityWatts ||
           abs(last.temp - battery.batteryTemperature) >= 1.0 {
            return true
        }
        return false
    }

    private var calibratedHealthCache: Int?
    private var lastCalibratedFetch: Date = .distantPast
    private var lastCalibratedAttempt: Date = .distantPast

    func metricsStream() -> AsyncStream<(BatteryMetrics, AdapterMetrics)> {
        AsyncStream { continuation in
            self.continuation = continuation

            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.stop()
                }
            }

            self.startNotifications()
        }
    }

    private func startNotifications() {
        logger.info("Starting IOKit monitoring")
        teardownIOKitObjects()

        batteryService = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("AppleSmartBattery")
        )
        if batteryService == 0 {
            logger.error("Failed to get AppleSmartBattery service")
        }

        guard batteryService != 0 else { return }

        notificationPort = IONotificationPortCreate(kIOMainPortDefault)
        guard let notificationPort else {
            logger.error("Failed to create IONotificationPort")
            IOObjectRelease(batteryService)
            batteryService = 0
            return
        }

        let notificationSource = IONotificationPortGetRunLoopSource(
            notificationPort
        ).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), notificationSource, .commonModes)

        let context = UnsafeMutableRawPointer(
            Unmanaged.passUnretained(self).toOpaque()
        )

        let callback: IOServiceInterestCallback = { refcon, _, _, _ in
            guard let refcon else { return }
            let monitor = Unmanaged<IOKitService>.fromOpaque(refcon)
                .takeUnretainedValue()
            MainActor.assumeIsolated {
                monitor.emitMetrics()
            }
        }

        let result = IOServiceAddInterestNotification(
            notificationPort,
            batteryService,
            kIOGeneralInterest,
            callback,
            context,
            &interestNotification
        )

        if result == KERN_SUCCESS {
            logger.info(
                "IORegistry interest notification registered for AppleSmartBattery"
            )
        } else {
            logger.error("Failed to register interest notification: \(result)")
        }

        emitMetrics()
        startRefreshLoop()
    }

    private nonisolated func teardownIOKitObjects() {
        if interestNotification != 0 {
            IOObjectRelease(interestNotification)
            interestNotification = 0
        }
        if let notificationPort {
            let source = IONotificationPortGetRunLoopSource(notificationPort)
                .takeUnretainedValue()
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            IONotificationPortDestroy(notificationPort)
            self.notificationPort = nil
        }
        if batteryService != 0 {
            IOObjectRelease(batteryService)
            batteryService = 0
        }
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
        calibratedHealthTask?.cancel()
        calibratedHealthTask = nil
        teardownIOKitObjects()
        continuation = nil
    }

    deinit {
        refreshTask?.cancel()
        calibratedHealthTask?.cancel()
        teardownIOKitObjects()
    }

    private func emitMetrics() {
        fetchCalibratedHealthIfNeeded()

        let powerInfo = getPowerSourceInfo() as? [String: Any]
        var batteryMetrics = BatteryMetrics()
        var adapterMetrics = AdapterMetrics()

        let percentages = getBatteryPercentages(powerInfo: powerInfo)
        batteryMetrics.batteryPercentage = percentages.displayed
        batteryMetrics.hardwareBatteryPercentage = percentages.hardware

        batteryMetrics.isCharging =
            powerInfo?[kIOPSIsChargingKey] as? Bool ?? false
        if batteryMetrics.isCharging {
            batteryMetrics.timeRemaining =
                getTimeToFull(powerInfo: powerInfo) ?? -1
        } else {
            batteryMetrics.timeRemaining =
                getTimeRemaining(powerInfo: powerInfo) ?? -1
        }

        var properties = [String: Any]()
        var propertiesCF: Unmanaged<CFMutableDictionary>?
        if IORegistryEntryCreateCFProperties(batteryService, &propertiesCF, kCFAllocatorDefault, 0) == kIOReturnSuccess,
           let dict = propertiesCF?.takeRetainedValue() as? [String: Any] {
            properties = dict
        }

        let capacities = BatteryReading.capacities(from: properties)
        batteryMetrics.currentCapacity = capacities.current ?? 0
        batteryMetrics.maxCapacity = capacities.maximum ?? 0
        batteryMetrics.rawBatteryHealth = BatteryReading.estimatedHealth(from: properties) ?? 100
        // Calibrated health (cached from system_profiler)
        batteryMetrics.calibratedBatteryHealth = calibratedHealthCache

        batteryMetrics.hasPowerSourceData = (powerInfo != nil)
        batteryMetrics.powerSampleTime = ProcessInfo.processInfo.systemUptime

        if let current = powerInfo?[kIOPSCurrentKey] as? NSNumber {
            batteryMetrics.osBatteryCurrent = BatteryReading.signedAmperage(current)
        } else if let amperage: Int = getPropertyValue(batteryService, key: "Amperage") {
            batteryMetrics.osBatteryCurrent = Double(amperage) / 1000.0
        } else if let instantAmperage: Int = getPropertyValue(batteryService, key: "InstantAmperage") {
            batteryMetrics.osBatteryCurrent = Double(instantAmperage) / 1000.0
        }

        batteryMetrics.fullChargeCapacityMAh = BatteryReading.fullChargeCapacityMAh(from: properties)

        batteryMetrics.externalConnected =
            getPropertyValue(batteryService, key: "ExternalConnected") ?? false
        batteryMetrics.systemInputPower = getSystemInputPowerWatts()
        batteryMetrics.outputPorts = getOutputPortPowers()
        batteryMetrics.outputPower = batteryMetrics.outputPorts.reduce(0) {
            $0 + $1.powerWatts
        }
        let accessories = getConnectedUSBAccessories()
        batteryMetrics.connectedAccessories = accessories
        batteryMetrics.hasMultiPort = accessories.contains(.hub)

        let adapterRatedWatts = getAdapterRatedWatts()
        adapterMetrics.adapterCapacityWatts = adapterRatedWatts ?? 0
        adapterMetrics.adapterConnected = (adapterRatedWatts ?? 0) > 0

        if let temp = getBatteryTemperature(powerInfo: powerInfo) {
            batteryMetrics.batteryTemperature = temp
        }

        batteryMetrics.cycleCount =
            getPropertyValue(batteryService, key: "CycleCount") ?? 0

        if shouldLogMetrics(batteryMetrics, adapter: adapterMetrics) {
            lastLoggedMetrics = (
                percent: batteryMetrics.batteryPercentage,
                isCharging: batteryMetrics.isCharging,
                timeRemaining: batteryMetrics.timeRemaining,
                connected: batteryMetrics.externalConnected,
                adapterWatts: adapterMetrics.adapterCapacityWatts,
                temp: batteryMetrics.batteryTemperature
            )
            lastLoggedMetricsTime = Date()
            logger.debug(
                "IOKit metrics: battery=\(batteryMetrics.batteryPercentage)%, hardwareBattery=\(batteryMetrics.hardwareBatteryPercentage)%, rawHealth=\(batteryMetrics.rawBatteryHealth)%, calibratedHealth=\(batteryMetrics.calibratedBatteryHealth.map(String.init) ?? "nil")%, charging=\(batteryMetrics.isCharging), temp=\(batteryMetrics.batteryTemperature)°C, cycles=\(batteryMetrics.cycleCount), timeRemaining=\(batteryMetrics.timeRemaining), externalConnected=\(batteryMetrics.externalConnected), adapterConnected=\(adapterMetrics.adapterConnected)"
            )
        }

        continuation?.yield((batteryMetrics, adapterMetrics))
    }

    private nonisolated func getPowerSourceInfo() -> CFDictionary? {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources =
            IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as Array
        guard let source = sources.first else { return nil }
        return IOPSGetPowerSourceDescription(snapshot, source)
            .takeUnretainedValue()
    }

    private nonisolated func getPropertyValue<T>(
        _ service: io_service_t,
        key: String
    ) -> T? {
        guard
            let prop = IORegistryEntryCreateCFProperty(
                service,
                key as CFString,
                kCFAllocatorDefault,
                0
            )
        else {
            return nil
        }
        return prop.takeRetainedValue() as? T
    }

    private func getBatteryPercentages(powerInfo: [String: Any]?) -> (
        displayed: Int, hardware: Int
    ) {
        let displayedPercent = powerInfo?[kIOPSCurrentCapacityKey] as? Int ?? 0

        let rawCurrentCapacity: Int =
            getPropertyValue(batteryService, key: "AppleRawCurrentCapacity")
                ?? 0
        let rawMaxCapacity: Int =
            getPropertyValue(batteryService, key: "AppleRawMaxCapacity") ?? 0

        let hardwarePercent: Int
        if rawMaxCapacity > 0 {
            hardwarePercent = (rawCurrentCapacity * 100) / rawMaxCapacity
        } else {
            let currentCapacity: Int =
                getPropertyValue(batteryService, key: "CurrentCapacity")
                    ?? displayedPercent
            hardwarePercent = currentCapacity
        }

        return (displayedPercent, hardwarePercent)
    }

    private func fetchCalibratedHealthIfNeeded() {
        guard calibratedHealthTask == nil else { return }

        let now = Date()
        let retryInterval: TimeInterval = calibratedHealthCache == nil ? 60 : 3600
        guard now.timeIntervalSince(lastCalibratedAttempt) >= retryInterval,
              calibratedHealthCache == nil || now.timeIntervalSince(lastCalibratedFetch) >= 3600
        else { return }

        lastCalibratedAttempt = now

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        proc.arguments = ["SPPowerDataType"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        calibratedHealthTask = Task { [weak self] in
            defer { self?.calibratedHealthTask = nil }
            let percent: Int? = await withTaskCancellationHandler {
                await Task.detached(priority: .utility) {
                    do {
                        try proc.run()
                    } catch {
                        return nil
                    }

                    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()

                    guard !Task.isCancelled,
                          let output = String(data: data, encoding: .utf8)
                    else {
                        return nil
                    }

                    // Look for: Maximum Capacity: 92%
                    let regex = try? NSRegularExpression(
                        pattern: #"Maximum Capacity:\s+(\d+)%"#,
                        options: .caseInsensitive
                    )
                    guard let match = regex?.firstMatch(
                        in: output,
                        options: [],
                        range: NSRange(output.startIndex..., in: output)
                    ),
                        let range = Range(match.range(at: 1), in: output),
                        let parsed = Int(output[range])
                    else {
                        return nil
                    }
                    return parsed
                }.value
            } onCancel: {
                if proc.isRunning {
                    proc.terminate()
                }
            }

            guard let self, !Task.isCancelled, let percent else { return }
            self.calibratedHealthCache = percent
            self.lastCalibratedFetch = Date()
        }
    }

    private func getTimeRemaining(powerInfo: [String: Any]?) -> Int? {
        if let timeToEmpty = powerInfo?[kIOPSTimeToEmptyKey] as? Int,
           timeToEmpty > 0,
           timeToEmpty != Int(kIOPSTimeRemainingUnknown),
           timeToEmpty != 65535
        {
            return timeToEmpty
        }

        // Modern macOS / Apple Silicon fallbacks:
        if let timeRemaining: Int = getPropertyValue(batteryService, key: "TimeRemaining"),
           timeRemaining > 0,
           timeRemaining != 65535,
           timeRemaining != Int(kIOPSTimeRemainingUnknown)
        {
            return timeRemaining
        }

        if let avgTimeToEmpty: Int = getPropertyValue(batteryService, key: "AvgTimeToEmpty"),
           avgTimeToEmpty > 0,
           avgTimeToEmpty != 65535,
           avgTimeToEmpty != Int(kIOPSTimeRemainingUnknown)
        {
            return avgTimeToEmpty
        }

        if let batteryData: [String: Any] = getPropertyValue(batteryService, key: "BatteryData"),
           let avgTimeToEmpty = batteryData["AvgTimeToEmpty"] as? Int,
           avgTimeToEmpty > 0,
           avgTimeToEmpty != 65535,
           avgTimeToEmpty != Int(kIOPSTimeRemainingUnknown)
        {
            return avgTimeToEmpty
        }

        let estimate = IOPSGetTimeRemainingEstimate()
        if estimate > 0, estimate != kIOPSTimeRemainingUnknown, estimate != kIOPSTimeRemainingUnlimited {
            return Int(estimate)
        }

        return nil
    }

    private func getTimeToFull(powerInfo: [String: Any]?) -> Int? {
        if let timeToFull = powerInfo?[kIOPSTimeToFullChargeKey] as? Int,
           timeToFull > 0,
           timeToFull != Int(kIOPSTimeRemainingUnknown),
           timeToFull != 65535
        {
            return timeToFull
        }

        if let avgTimeToFull: Int = getPropertyValue(batteryService, key: "AvgTimeToFull"),
           avgTimeToFull > 0,
           avgTimeToFull != 65535,
           avgTimeToFull != Int(kIOPSTimeRemainingUnknown)
        {
            return avgTimeToFull
        }

        if let batteryData: [String: Any] = getPropertyValue(batteryService, key: "BatteryData"),
           let avgTimeToFull = batteryData["AvgTimeToFull"] as? Int,
           avgTimeToFull > 0,
           avgTimeToFull != 65535,
           avgTimeToFull != Int(kIOPSTimeRemainingUnknown)
        {
            return avgTimeToFull
        }

        return nil
    }

    private func getAdapterRatedWatts() -> Int? {
        guard
            let adapterDetails: [String: Any] = getPropertyValue(
                batteryService,
                key: "AdapterDetails"
            ),
            let watts = adapterDetails["Watts"] as? Int,
            watts > 0
        else {
            return nil
        }
        return watts
    }

    private func getBatteryTemperature(powerInfo: [String: Any]?) -> Double? {
        if let powerInfo,
           let temp = powerInfo[kIOPSTemperatureKey] as? Int,
           temp > 0
        {
            return decikelvinToCelsius(temp)
        }

        if let temp: Int = getPropertyValue(
                batteryService,
                key: "Temperature"
            ),
            temp > 0, temp <= 5000
        {
            return decikelvinToCelsius(temp)
        }

        do {
            return try smc_power.SMCBattery.getTemperature()
        } catch {
            logger.debug("Failed to get battery temperature via SMC: \(error.localizedDescription)")
            return nil
        }
    }

    private nonisolated func decikelvinToCelsius(_ decikelvin: Int) -> Double? {
        let celsius = (Double(decikelvin) / 10.0) - 273.15
        return (0 ... 80).contains(celsius) ? celsius : nil
    }

    private func getBatteryCapacities() -> (current: Int, max: Int, design: Int) {
        let currentCapacity: Int =
            getPropertyValue(batteryService, key: "AppleRawCurrentCapacity")
                ?? 0
        let maxCapacity: Int =
            getPropertyValue(batteryService, key: "AppleRawMaxCapacity") ?? 0
        let designCapacity: Int =
            getPropertyValue(batteryService, key: "DesignCapacity") ?? 0

        return (currentCapacity, maxCapacity, designCapacity)
    }

    private func getSystemInputPowerWatts() -> Double {
        guard
            let telemetry: [String: Any] = getPropertyValue(
                batteryService,
                key: "PowerTelemetryData"
            )
        else {
            return 0
        }

        if let systemPowerMilliwatts = telemetry["SystemPowerIn"] as? NSNumber {
            return max(0, systemPowerMilliwatts.doubleValue / 1000.0)
        }

        if let systemLoadMilliwatts = telemetry["SystemLoad"] as? NSNumber {
            return max(0, systemLoadMilliwatts.doubleValue / 1000.0)
        }

        return 0
    }

    private func getOutputPowerWatts() -> Double {
        getOutputPortPowers().reduce(0) { $0 + $1.powerWatts }
    }

    private func getOutputPortPowers() -> [OutputPortPower] {
        guard
            let powerOutDetails: [[String: Any]] = getPropertyValue(
                batteryService,
                key: "PowerOutDetails"
            )
        else {
            return []
        }

        return powerOutDetails.compactMap { detail in
            guard let portIndex = (detail["PortIndex"] as? NSNumber)?.intValue
            else {
                return nil
            }

            let milliwatts: Double
            if let wattsMilliwatts = detail["Watts"] as? NSNumber {
                milliwatts = wattsMilliwatts.doubleValue
            } else if let currentMilliamps = detail["Current"] as? NSNumber,
                      let voltageMillivolts = detail["AdapterVoltage"] as? NSNumber
            {
                milliwatts =
                    currentMilliamps.doubleValue * voltageMillivolts.doubleValue
                        / 1000.0
            } else {
                milliwatts = 0
            }

            let watts = max(0, milliwatts / 1000.0)
            guard watts >= 2.0 else { return nil }
            return OutputPortPower(portIndex: portIndex, powerWatts: watts)
        }
        .sorted { $0.portIndex < $1.portIndex }
    }

    private func startRefreshLoop() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                self?.emitMetrics()
            }
        }
    }

    private func getConnectedUSBAccessories() -> [AccessoryType] {
        var iterator: io_iterator_t = 0
        let matchingDict = IOServiceMatching("IOUSBHostDevice")
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, matchingDict, &iterator)
        defer {
            if iterator != 0 {
                IOObjectRelease(iterator)
            }
        }

        var portGroups: [UInt32: [AccessoryType]] = [:]

        if result == kIOReturnSuccess, iterator != 0 {
            defer { IOObjectRelease(iterator) }
            var service = IOIteratorNext(iterator)
            while service != 0 {
                if let name = IORegistryEntryCreateCFProperty(service, "USB Product Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
                    let lower = name.lowercased()
                    // Exclude internal Apple devices like Trackpad, Keyboard, Camera, Headset, Touch Bar
                    if !lower.contains("trackpad"), !lower.contains("keyboard"), !lower.contains("camera"), !lower.contains("headset"), !lower.contains("touch bar"), !lower.contains("bcm20702"), !lower.contains("bluetooth"), !lower.contains("ambient light"), !lower.contains("apple internal") {
                        var type: AccessoryType = .unknown
                        if lower.contains("iphone") || lower.contains("ipad") || lower.contains("ipod") || lower.contains("pixel") || lower.contains("galaxy") || lower.contains("phone") {
                            type = .phone
                        } else if lower.contains("disk") || lower.contains("drive") || lower.contains("storage") || lower.contains("sandisk") || lower.contains("flash") {
                            type = .storage
                        } else if lower.contains("lan") || lower.contains("ethernet") || lower.contains("network") {
                            type = .network
                        } else if lower.contains("print") {
                            type = .printer
                        } else if lower.contains("display") || lower.contains("monitor") || lower.contains("screen") {
                            type = .display
                        } else if lower.contains("hub") {
                            type = .hub
                        } else {
                            type = .unknown
                        }

                        if let locationID = IORegistryEntryCreateCFProperty(service, "locationID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? UInt32 {
                            let rootPort = locationID & 0xFFF0_0000
                            portGroups[rootPort, default: []].append(type)
                        }
                    }
                }
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
        }

        return portGroups.values.map { items in
            if items.count > 1 {
                return .hub
            }
            return items.first ?? .unknown
        }
    }
}
