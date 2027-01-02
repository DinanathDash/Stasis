import Foundation
import Observation
import os.log
import smc_power

enum XPCError: LocalizedError {
    case helperUnavailable
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .helperUnavailable:
            "XPC helper is unavailable"
        case let .commandFailed(message):
            "Command failed: \(message)"
        }
    }
}

nonisolated struct ChargingStateStabilizer {
    private enum TransitionCandidate {
        case charging
        case notCharging
    }

    let powerThresholdWatts: Double
    let confirmationSamples: Int

    private(set) var isCharging: Bool = false
    private var hasSMCSample: Bool = false
    private var latestBatteryPower: Double = 0
    private var lastIOKitIsCharging: Bool = false
    private var candidate: TransitionCandidate?
    private var candidateCount: Int = 0

    init(
        powerThresholdWatts: Double = 0.8,
        confirmationSamples: Int = 2
    ) {
        self.powerThresholdWatts = powerThresholdWatts
        self.confirmationSamples = max(1, confirmationSamples)
    }

    mutating func updateFromIOKit(
        externalConnected: Bool,
        ioKitIsCharging: Bool
    ) -> (isCharging: Bool, shouldPollSMC: Bool) {
        guard externalConnected else {
            resetDisconnected()
            return (false, false)
        }

        let risingEdge = ioKitIsCharging && !lastIOKitIsCharging
        let fallingEdge = !ioKitIsCharging && lastIOKitIsCharging
        lastIOKitIsCharging = ioKitIsCharging

        guard hasSMCSample else {
            isCharging = ioKitIsCharging
            return (isCharging, false)
        }

        if isCharging && !ioKitIsCharging {
            if latestBatteryPower <= powerThresholdWatts {
                isCharging = false
                clearCandidate()
            } else if fallingEdge {
                // SMC sample may be stale from before charging stopped; refresh immediately.
                return (isCharging, true)
            }
        } else if !isCharging && risingEdge && latestBatteryPower >= -powerThresholdWatts {
            isCharging = true
            clearCandidate()
            return (true, true)
        }

        return (isCharging, false)
    }

    mutating func updateFromSMC(
        externalConnected: Bool,
        batteryPower: Double,
        ioKitIsCharging: Bool
    ) -> (isCharging: Bool, needsFollowUpPoll: Bool) {
        let hadSMCSample = hasSMCSample
        let risingEdge = ioKitIsCharging && !lastIOKitIsCharging
        hasSMCSample = true
        latestBatteryPower = batteryPower
        lastIOKitIsCharging = ioKitIsCharging

        guard externalConnected else {
            resetDisconnected()
            return (false, false)
        }

        if batteryPower > powerThresholdWatts {
            if isCharging {
                clearCandidate()
                return (true, false)
            }
            if ioKitIsCharging {
                isCharging = true
                clearCandidate()
                return (true, false)
            }
            if recordCandidate(.charging) {
                isCharging = true
                return (true, false)
            }
            return (false, true)
        }

        if batteryPower < -powerThresholdWatts {
            if !isCharging {
                clearCandidate()
                return (false, false)
            }
            if !ioKitIsCharging {
                isCharging = false
                clearCandidate()
                return (false, false)
            }
            if recordCandidate(.notCharging) {
                isCharging = false
                return (false, false)
            }
            return (true, true)
        }

        clearCandidate()
        // When charging stops and adapter carries system load, battery power settles near 0W
        // without going below -powerThresholdWatts; clear isCharging once IOKit agrees.
        if isCharging && !ioKitIsCharging {
            isCharging = false
        } else if !isCharging && ioKitIsCharging && (!hadSMCSample || (risingEdge && batteryPower >= 0)) {
            isCharging = true
        }
        return (isCharging, false)
    }

    private mutating func recordCandidate(_ nextCandidate: TransitionCandidate) -> Bool {
        if candidate == nextCandidate {
            candidateCount += 1
        } else {
            candidate = nextCandidate
            candidateCount = 1
        }

        guard candidateCount >= confirmationSamples else {
            return false
        }

        clearCandidate()
        return true
    }

    private mutating func clearCandidate() {
        candidate = nil
        candidateCount = 0
    }

    private mutating func resetDisconnected() {
        isCharging = false
        hasSMCSample = false
        latestBatteryPower = 0
        lastIOKitIsCharging = false
        clearCandidate()
    }
}

struct PowerPollGate {
    private var generation = 0
    private var inFlight = false
    private var needsImmediatePoll = false

    mutating func begin(fastPolling: Bool) -> Int? {
        // Reopening the menu can race cancellation of the previous XPC call.
        guard !inFlight else {
            if fastPolling { needsImmediatePoll = true }
            return nil
        }
        inFlight = true
        return generation
    }

    mutating func finish() -> Bool {
        inFlight = false
        defer { needsImmediatePoll = false }
        return needsImmediatePoll
    }

    mutating func cancelPending() {
        needsImmediatePoll = false
    }

    mutating func invalidate() {
        generation &+= 1
    }

    func accepts(_ token: Int, cancelled: Bool) -> Bool {
        !cancelled && token == generation
    }
}

@MainActor
@Observable
class BatteryService {
    var metrics = BatteryMetrics()
    var adapterMetrics = AdapterMetrics()
    private(set) var controlState = BatteryControlState()
    private(set) var deviceCapabilities = DeviceCapabilities(
        chargingControl: false,
        adapterControl: false,
        hasMagSafe: false,
        magsafeLEDControl: false
    )

    private let xpcManager = SMCReaderConnection(
        serviceName: "com.dinanathdash.stasis.helper"
    )
    private let ioKitService = IOKitService()

    @ObservationIgnored private nonisolated(unsafe) var ioKitMonitorTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var smcPollTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var backgroundPollTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var delayedPollTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var confirmationPollTask: Task<Void, Never>?
    private var chargingStateStabilizer = ChargingStateStabilizer(
        powerThresholdWatts: 0.8,
        confirmationSamples: 2
    )
    private var latestIOKitIsCharging: Bool = false
    enum FastPollingSource {
        case menu, dashboard
    }

    private var fastPollingSources: Set<FastPollingSource> = []
    private var pollGate = PowerPollGate()
    private(set) var helperSampleTime: TimeInterval?
    @ObservationIgnored var onPowerSample: ((BatteryMetrics, AdapterMetrics, TimeInterval?, Bool) -> Void)?

    private nonisolated let logger = StasisLog(category: "BatteryService")

    init() {
        logger.info("BatteryService initialized")
        xpcManager.connect()
        // Start monitoring right away
        startIOKitMonitoring()
        startBackgroundPolling()
    }

    func loadCapabilities() async {
        let logger = self.logger
        let fallback = DeviceCapabilities(
            chargingControl: false,
            adapterControl: false,
            hasMagSafe: false,
            magsafeLEDControl: false
        )
        let gate = XPCValueGate<DeviceCapabilities>()
        let capabilities: DeviceCapabilities = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation, timeout: .seconds(5), timeoutValue: fallback)

                guard let helper = xpcManager.getHelper(errorHandler: { error in
                    logger.error("XPC error loading capabilities: \(error.localizedDescription)")
                    gate.finish(returning: fallback)
                }) else {
                    logger.warning("Helper unavailable for capability probe")
                    gate.finish(returning: fallback)
                    return
                }

                helper.getCapabilities { chargingControl, adapterControl, hasMagSafe, magsafeLEDControl, nativeMode, dischargeOnlyFallback in
                    gate.finish(
                        returning: DeviceCapabilities(
                            chargingControl: chargingControl,
                            adapterControl: adapterControl,
                            hasMagSafe: hasMagSafe,
                            magsafeLEDControl: magsafeLEDControl,
                            nativeMode: nativeMode,
                            dischargeOnlyFallback: dischargeOnlyFallback
                        )
                    )
                }
            }
        } onCancel: {
            gate.finish(returning: fallback)
        }

        if capabilities.chargingControl || capabilities.adapterControl || capabilities.hasMagSafe || capabilities.nativeMode {
            xpcManager.markHealthy()
        }
        deviceCapabilities = capabilities
        logger.info(
            "Capabilities loaded: charging=\(capabilities.chargingControl), adapter=\(capabilities.adapterControl), magSafe=\(capabilities.hasMagSafe)"
        )
    }

    private func startIOKitMonitoring() {
        logger.info("Starting IOKit monitoring in main app")
        ioKitMonitorTask = Task { [weak self] in
            guard let stream = self?.ioKitService.metricsStream() else { return }
            for await (newBatteryMetrics, newAdapterMetrics) in stream {
                guard !Task.isCancelled else { break }
                self?.handleIOKitUpdate(newBatteryMetrics, adapterUpdate: newAdapterMetrics)
            }
        }
    }

    private func startBackgroundPolling() {
        backgroundPollTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            if self.smcPollTask == nil {
                await self.pollSMCOnce()
            }

            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                if self.smcPollTask == nil {
                    await self.pollSMCOnce()
                }
            }
        }
    }

    func enableFastPolling(for source: FastPollingSource = .menu) {
        guard fastPollingSources.insert(source).inserted, smcPollTask == nil else { return }

        logger.info("Enabling fast SMC polling")
        ioKitService.setFastRefresh(true)
        confirmationPollTask?.cancel()
        confirmationPollTask = nil

        smcPollTask = Task { [weak self] in
            await self?.pollSMCOnce()
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    break
                }
                guard let self, !Task.isCancelled else { break }
                await self.pollSMCOnce()
            }
        }
    }

    func toggleLowPowerMode() async throws {
        let currentState = ProcessInfo.processInfo.isLowPowerModeEnabled
        let newState = !currentState
        logger.info("Toggling Low Power Mode to \(newState)")
        try await ChargingHelperManager.shared.setLowPowerMode(newState)
        scheduleSinglePoll(delay: .zero)
    }

    func scheduleSinglePoll(delay: Duration = .seconds(3)) {
        delayedPollTask?.cancel()
        delayedPollTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.pollSMCOnce()
        }
    }

    private func scheduleConfirmationPoll(delay: Duration) {
        confirmationPollTask?.cancel()
        confirmationPollTask = Task { [weak self] in
            defer { self?.confirmationPollTask = nil }
            do {
                if delay > .zero {
                    try await Task.sleep(for: delay)
                }
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.pollSMCOnce()
        }
    }

    func disableFastPolling(for source: FastPollingSource = .menu) {
        guard fastPollingSources.remove(source) != nil, fastPollingSources.isEmpty else { return }
        pollGate.cancelPending()

        logger.info("Disabling fast SMC polling")
        smcPollTask?.cancel()
        smcPollTask = nil
        ioKitService.setFastRefresh(false)
    }

    private func fetchSMCBatteryData() async -> SMCBatteryReading? {
        let logger = self.logger
        let gate = XPCValueGate<SMCBatteryReading?>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation, timeout: .seconds(4), timeoutValue: nil)

                guard let helper = xpcManager.getHelper(errorHandler: { error in
                    logger.error("XPC error during SMC battery poll: \(error.localizedDescription)")
                    gate.finish(returning: nil)
                }) else {
                    gate.finish(returning: nil)
                    return
                }

                helper.readBatteryMetrics { batteryVoltage, batteryCurrent, batteryPower, errorMsg in
                    if let errorMsg = errorMsg {
                        logger.error("SMC battery read failed in helper: \(errorMsg)")
                        gate.finish(returning: nil)
                    } else {
                        gate.finish(
                            returning: SMCBatteryReading(
                                batteryVoltage: batteryVoltage,
                                batteryCurrent: batteryCurrent,
                                batteryPower: batteryPower
                            )
                        )
                    }
                }
            }
        } onCancel: {
            gate.finish(returning: nil)
        }
    }

    private func fetchSMCAdapterData() async -> SMCAdapterReading? {
        let logger = self.logger
        let gate = XPCValueGate<SMCAdapterReading?>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation, timeout: .seconds(4), timeoutValue: nil)

                guard let helper = xpcManager.getHelper(errorHandler: { error in
                    logger.error("XPC error during SMC adapter poll: \(error.localizedDescription)")
                    gate.finish(returning: nil)
                }) else {
                    gate.finish(returning: nil)
                    return
                }

                helper.readAdapterMetrics { adapterVoltage, adapterCurrent, adapterPower, errorMsg in
                    if let errorMsg = errorMsg {
                        logger.error("SMC adapter read failed in helper: \(errorMsg)")
                        gate.finish(returning: nil)
                    } else {
                        gate.finish(
                            returning: SMCAdapterReading(
                                adapterVoltage: adapterVoltage,
                                adapterCurrent: adapterCurrent,
                                adapterPower: adapterPower
                            )
                        )
                    }
                }
            }
        } onCancel: {
            gate.finish(returning: nil)
        }
    }

    func invalidateHelperSample() {
        pollGate.invalidate()
        helperSampleTime = nil
        metrics.hasPowerReading = false
    }

    func invalidateAfterWake() {
        invalidateHelperSample()
        metrics.powerSampleTime = nil
        metrics.powerSnapshot = nil
    }

    private func pollSMCOnce() async {
        guard !Task.isCancelled, let generation = pollGate.begin(fastPolling: !fastPollingSources.isEmpty) else { return }
        defer {
            if pollGate.finish() { scheduleSinglePoll(delay: .zero) }
        }

        let sampleTime = ProcessInfo.processInfo.systemUptime
        async let batteryData = fetchSMCBatteryData()
        async let adapterData = fetchSMCAdapterData()
        let readings = await (batteryData, adapterData)
        guard pollGate.accepts(generation, cancelled: Task.isCancelled) else { return }
        guard let batteryReading = readings.0, let adapterReading = readings.1 else {
            invalidateHelperSample()
            publishPowerSample()
            logger.error("No helper available for SMC battery polling")
            return
        }
        xpcManager.markHealthy()
        helperSampleTime = sampleTime

        var updatedBattery = metrics
        updatedBattery.hasPowerReading = true
        updatedBattery.batteryVoltage = batteryReading.batteryVoltage
        updatedBattery.batteryCurrent = batteryReading.batteryCurrent
        updatedBattery.batteryPower = batteryReading.batteryPower

        var updatedAdapter = adapterMetrics
        updatedAdapter.adapterVoltage = adapterReading.adapterVoltage
        updatedAdapter.adapterCurrent = adapterReading.adapterCurrent
        updatedAdapter.adapterPower = adapterReading.adapterPower

        let stabilization = chargingStateStabilizer.updateFromSMC(
            externalConnected: updatedBattery.externalConnected,
            batteryPower: batteryReading.batteryPower,
            ioKitIsCharging: latestIOKitIsCharging
        )
        updatedBattery.isCharging = stabilization.isCharging

        if updatedBattery != metrics {
            metrics = updatedBattery
        }
        if updatedAdapter != adapterMetrics {
            adapterMetrics = updatedAdapter
        }
        updateControlState(from: updatedBattery, adapter: updatedAdapter)
        publishPowerSample()

        if stabilization.needsFollowUpPoll, smcPollTask == nil {
            scheduleConfirmationPoll(delay: .seconds(1))
        }
    }

    private func handleIOKitUpdate(_ newBatteryMetrics: BatteryMetrics, adapterUpdate: AdapterMetrics) {
        latestIOKitIsCharging = newBatteryMetrics.isCharging

        let connectionChanged =
            newBatteryMetrics.externalConnected != metrics.externalConnected ||
            adapterUpdate.adapterConnected != adapterMetrics.adapterConnected

        if connectionChanged { invalidateHelperSample() }
        var updatedBattery = newBatteryMetrics
        updatedBattery.hasPowerReading = metrics.hasPowerReading
        updatedBattery.batteryVoltage = metrics.batteryVoltage
        updatedBattery.batteryCurrent = metrics.batteryCurrent
        updatedBattery.batteryPower = metrics.batteryPower

        let stabilization = chargingStateStabilizer.updateFromIOKit(
            externalConnected: updatedBattery.externalConnected,
            ioKitIsCharging: newBatteryMetrics.isCharging
        )
        updatedBattery.isCharging = stabilization.isCharging

        if updatedBattery != metrics {
            metrics = updatedBattery
        }

        var updatedAdapter = adapterUpdate
        updatedAdapter.adapterVoltage = adapterMetrics.adapterVoltage
        updatedAdapter.adapterCurrent = adapterMetrics.adapterCurrent
        updatedAdapter.adapterPower = adapterMetrics.adapterPower

        if updatedAdapter != adapterMetrics {
            adapterMetrics = updatedAdapter
        }

        updateControlState(from: updatedBattery, adapter: updatedAdapter)
        publishPowerSample()

        if smcPollTask == nil {
            if stabilization.shouldPollSMC {
                scheduleConfirmationPoll(delay: .zero)
            } else if connectionChanged {
                scheduleConfirmationPoll(delay: .milliseconds(500))
            }
        }
    }

    private func publishPowerSample() {
        onPowerSample?(metrics, adapterMetrics, helperSampleTime, fastPollingSources.contains(.dashboard))
    }

    private func updateControlState(from metrics: BatteryMetrics, adapter: AdapterMetrics) {
        let newState = BatteryControlState(
            batteryPercentage: metrics.batteryPercentage,
            hardwareBatteryPercentage: metrics.hardwareBatteryPercentage,
            adapterConnected: adapter.adapterConnected,
            batteryTemperature: metrics.batteryTemperature
        )
        if newState != controlState {
            controlState = newState
        }
    }

    private func performChargingHelperCommand(
        _ invoke: (ChargingHelperProtocol, @escaping @Sendable (Bool, String?) -> Void) -> Void
    ) async throws {
        let gate = XPCCommandGate()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.attach(continuation, timeout: .seconds(8))

                guard let helper = ChargingHelperManager.shared.getHelper(errorHandler: { error in
                    gate.finish(throwing: XPCError.commandFailed(error.localizedDescription))
                }) else {
                    gate.finish(throwing: XPCError.helperUnavailable)
                    return
                }

                invoke(helper) { success, errorMessage in
                    if success {
                        gate.finish()
                    } else {
                        gate.finish(throwing: XPCError.commandFailed(errorMessage ?? "Unknown error"))
                    }
                }
            }
        } onCancel: {
            gate.finish(throwing: CancellationError())
        }
    }

    func setSettings(settings: [String: NSObject & Sendable]) async throws {
        try await performChargingHelperCommand { helper, reply in
            helper.setSettings(settings: settings, reply: reply)
        }
    }

    func chargeToLimit() async throws {
        try await performChargingHelperCommand { helper, reply in
            helper.chargeToLimit(reply: reply)
        }
    }

    func chargeToFull() async throws {
        try await performChargingHelperCommand { helper, reply in
            helper.chargeToFull(reply: reply)
        }
    }

    func disableCharging() async throws {
        try await performChargingHelperCommand { helper, reply in
            helper.disableCharging(reply: reply)
        }
    }

    func cancelOverride() async throws {
        try await performChargingHelperCommand { helper, reply in
            helper.cancelOverride(reply: reply)
        }
    }

    func disablePowerAdapter() async throws {
        try await performChargingHelperCommand { helper, reply in
            helper.disablePowerAdapter(reply: reply)
        }
    }

    func enablePowerAdapter() async throws {
        try await performChargingHelperCommand { helper, reply in
            helper.enablePowerAdapter(reply: reply)
        }
    }

    func manageMagsafeLED(target: MagSafeLEDState) async throws {
        try await performChargingHelperCommand { helper, reply in
            helper.manageMagsafeLED(target: target.rawValue, reply: reply)
        }
    }

    func stop() {
        logger.info("BatteryService stopping")
        onPowerSample = nil
        fastPollingSources.removeAll()
        pollGate.cancelPending()
        ioKitMonitorTask?.cancel()
        ioKitMonitorTask = nil
        smcPollTask?.cancel()
        smcPollTask = nil
        backgroundPollTask?.cancel()
        backgroundPollTask = nil
        delayedPollTask?.cancel()
        delayedPollTask = nil
        confirmationPollTask?.cancel()
        confirmationPollTask = nil
        ioKitService.stop()
        xpcManager.disconnect()
    }

    deinit {
        ioKitMonitorTask?.cancel()
        smcPollTask?.cancel()
        backgroundPollTask?.cancel()
        delayedPollTask?.cancel()
        confirmationPollTask?.cancel()
        ioKitService.stop()
    }
}

private nonisolated final class XPCValueGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var pendingValue: T?
    private var isFinished = false

    func attach(_ continuation: CheckedContinuation<T, Never>, timeout: Duration, timeoutValue: T) {
        lock.lock()
        if isFinished, let pendingValue {
            lock.unlock()
            continuation.resume(returning: pendingValue)
            return
        }
        self.continuation = continuation
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            self?.finish(returning: timeoutValue)
        }
        self.timeoutTask = timer
        lock.unlock()
    }

    func finish(returning value: T) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        pendingValue = value
        let cont = continuation
        let timer = timeoutTask
        continuation = nil
        timeoutTask = nil
        lock.unlock()

        timer?.cancel()
        cont?.resume(returning: value)
    }
}

private nonisolated final class XPCCommandGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var pendingResult: Result<Void, Error>?
    private var isFinished = false

    func attach(_ continuation: CheckedContinuation<Void, Error>, timeout: Duration) {
        lock.lock()
        if isFinished, let pendingResult {
            lock.unlock()
            continuation.resume(with: pendingResult)
            return
        }
        self.continuation = continuation
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            self?.finish(throwing: XPCError.commandFailed("Helper request timed out"))
        }
        self.timeoutTask = timer
        lock.unlock()
    }

    func finish() {
        complete(with: .success(()))
    }

    func finish(throwing error: Error) {
        complete(with: .failure(error))
    }

    private func complete(with result: Result<Void, Error>) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        pendingResult = result
        let cont = continuation
        let timer = timeoutTask
        continuation = nil
        timeoutTask = nil
        lock.unlock()

        timer?.cancel()
        cont?.resume(with: result)
    }
}
