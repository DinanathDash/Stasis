import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import os.log
import smc_power

nonisolated final class IOKitService: @unchecked Sendable {
    private let workerQueue = DispatchQueue(
        label: "com.dinanathdash.stasis.iokit",
        qos: .utility
    )
    private let workerQueueKey = DispatchSpecificKey<UInt8>()

    private var notificationPort: IONotificationPortRef?
    private var interestNotification: io_object_t = 0
    private var batteryService: io_service_t = 0

    private var continuation: AsyncStream<(BatteryMetrics, AdapterMetrics)>.Continuation?
    private var refreshTimer: DispatchSourceTimer?
    private var isFastRefresh = false
    private var activeCalibratedBox: LockedProcessBox?
    private var isCalibratedFetchInFlight = false

    private let logger = StasisLog(category: "IOKitService")
    private var lastLoggedMetrics: (percent: Int, isCharging: Bool, timeRemaining: Int, connected: Bool, adapterWatts: Int, temp: Double)?
    private var lastLoggedMetricsTime: Date = .distantPast

    init() {
        workerQueue.setSpecific(key: workerQueueKey, value: 1)
    }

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
            continuation.onTermination = { [weak self] _ in
                self?.stop()
            }

            self.workerQueue.async { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                self.continuation?.finish()
                self.continuation = continuation
                self.startNotifications()
            }
        }
    }

    func setFastRefresh(_ enabled: Bool) {
        workerQueue.async { [weak self] in
            guard let self, self.isFastRefresh != enabled else { return }
            self.isFastRefresh = enabled
            if self.refreshTimer != nil {
                self.scheduleRefreshTimer()
                if enabled {
                    self.emitMetrics()
                }
            }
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

        IONotificationPortSetDispatchQueue(notificationPort, workerQueue)

        let context = UnsafeMutableRawPointer(
            Unmanaged.passUnretained(self).toOpaque()
        )

        let callback: IOServiceInterestCallback = { refcon, _, _, _ in
            guard let refcon else { return }
            let monitor = Unmanaged<IOKitService>.fromOpaque(refcon)
                .takeUnretainedValue()
            monitor.emitMetrics()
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
        scheduleRefreshTimer()
    }

    private func teardownIOKitObjects() {
        if interestNotification != 0 {
            IOObjectRelease(interestNotification)
            interestNotification = 0
        }
        if let notificationPort {
            IONotificationPortDestroy(notificationPort)
            self.notificationPort = nil
        }
        if batteryService != 0 {
            IOObjectRelease(batteryService)
            batteryService = 0
        }
    }

    func stop() {
        if DispatchQueue.getSpecific(key: workerQueueKey) != nil {
            stopOnWorker()
        } else {
            workerQueue.async { [weak self] in
                self?.stopOnWorker()
            }
        }
    }

    private func stopOnWorker() {
        refreshTimer?.cancel()
        refreshTimer = nil
        activeCalibratedBox?.terminate()
        activeCalibratedBox = nil
        isCalibratedFetchInFlight = false
        teardownIOKitObjects()
        continuation?.finish()
        continuation = nil
    }

    deinit {
        if DispatchQueue.getSpecific(key: workerQueueKey) != nil {
            stopOnWorker()
        } else {
            workerQueue.sync {
                stopOnWorker()
            }
        }
    }

    private func emitMetrics() {
        guard batteryService != 0 else { return }
        fetchCalibratedHealthIfNeeded()

        let powerInfo = getPowerSourceInfo()
        lazy var estimateSeconds = IOPSGetTimeRemainingEstimate()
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
                getTimeRemaining(powerInfo: powerInfo, estimateSeconds: estimateSeconds) ?? -1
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
        batteryMetrics.powerSnapshot = DashboardBatterySnapshot(
            properties: properties, powerInfo: powerInfo ?? [:], estimateSeconds: estimateSeconds
        )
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

    private func getPowerSourceInfo() -> [String: Any]? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let info = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
                  info[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  info[kIOPSIsPresentKey] as? Bool != false else { continue }
            return info
        }
        return nil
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
        guard !isCalibratedFetchInFlight else { return }

        let now = Date()
        let retryInterval: TimeInterval = calibratedHealthCache == nil ? 60 : 3600
        guard now.timeIntervalSince(lastCalibratedAttempt) >= retryInterval,
              calibratedHealthCache == nil || now.timeIntervalSince(lastCalibratedFetch) >= 3600
        else { return }

        lastCalibratedAttempt = now
        isCalibratedFetchInFlight = true

        let box = LockedProcessBox()
        activeCalibratedBox = box

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            proc.arguments = ["SPPowerDataType"]
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice

            let timeoutItem = DispatchWorkItem {
                box.terminate()
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15, execute: timeoutItem)

            var parsedPercent: Int?
            if box.run(proc) {
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                try? outPipe.fileHandleForReading.close()
                proc.waitUntilExit()
                timeoutItem.cancel()

                if !box.wasCancelled,
                   proc.terminationStatus == 0,
                   let output = String(data: data, encoding: .utf8)
                {
                    parsedPercent = Self.parseCalibratedHealth(from: output)
                }
            } else {
                timeoutItem.cancel()
                try? outPipe.fileHandleForReading.close()
            }

            let resolvedPercent = parsedPercent
            self?.workerQueue.async { [weak self] in
                guard let self else { return }
                if self.activeCalibratedBox === box {
                    self.activeCalibratedBox = nil
                }
                self.isCalibratedFetchInFlight = false
                guard !box.wasCancelled, let resolvedPercent else { return }
                self.calibratedHealthCache = resolvedPercent
                self.lastCalibratedFetch = Date()
            }
        }
    }

    private static let maxCapacityRegex = try? NSRegularExpression(
        pattern: #"Maximum Capacity:\s+(\d+)%"#,
        options: .caseInsensitive
    )

    private static func parseCalibratedHealth(from output: String) -> Int? {
        guard let match = maxCapacityRegex?.firstMatch(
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
    }

    private func getTimeRemaining(
        powerInfo: [String: Any]?, estimateSeconds: @autoclosure () -> TimeInterval
    ) -> Int? {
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

        let estimate = estimateSeconds()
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

    private func scheduleRefreshTimer() {
        refreshTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: workerQueue)
        let interval: DispatchTimeInterval = isFastRefresh ? .seconds(1) : .seconds(2)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            self?.emitMetrics()
        }
        refreshTimer = timer
        timer.resume()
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

private nonisolated final class LockedProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func run(_ process: Process) -> Bool {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return false
        }
        self.process = process
        do {
            try process.run()
            lock.unlock()
            return true
        } catch {
            self.process = nil
            lock.unlock()
            return false
        }
    }

    func terminate() {
        lock.lock()
        cancelled = true
        let running = process
        lock.unlock()

        if let running, running.isRunning {
            running.terminate()
        }
    }
}
