import AppKit
import Defaults
import Foundation
import Observation
import os.log

@MainActor
@Observable
class CalibrationManager {
    private let batteryService: BatteryService
    private let chargeManager: ChargeManager

    @ObservationIgnored private nonisolated(unsafe) var metricsObservation: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var statusObservation: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var schedulerTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var evaluationTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var restoreTask: Task<Void, Never>?

    private var hasRestoredForIdle = true
    private var lastRestingStepApplyDate: Date?
    private var lastStepApplyDate: Date?
    private var lastAppliedStatus: CalibrationStatus?
    private var suppressedStatusEvaluation: CalibrationStatus?
    private var isPresentingPermissionAlert = false

    private let logger = StasisLog(category: "CalibrationManager")

    init(batteryService: BatteryService, chargeManager: ChargeManager) {
        self.batteryService = batteryService
        self.chargeManager = chargeManager
        hasRestoredForIdle = (Defaults[.calibrationStatus] == .idle)
        startObservingMetrics()
        updateSchedulerState()
    }

    private func startObservingMetrics() {
        let batteryService = self.batteryService
        metricsObservation = Task { [weak self] in
            while !Task.isCancelled {
                let isAlive: Bool = {
                    guard let self else { return false }
                    self.scheduleEvaluation(metrics: batteryService.metrics)
                    return true
                }()
                guard isAlive else { return }
                await Self.waitForMetricsChange(on: batteryService)
            }
        }

        statusObservation = Task { [weak self] in
            for await _ in Defaults.updates([.calibrationStatus, .enableAutomaticCalibration], initial: false) {
                guard let self, !Task.isCancelled else { return }
                self.updateSchedulerState()

                let status = Defaults[.calibrationStatus]
                if status == .idle {
                    self.lastRestingStepApplyDate = nil
                    self.lastStepApplyDate = nil
                    self.lastAppliedStatus = nil
                    self.suppressedStatusEvaluation = nil
                    if !self.hasRestoredForIdle {
                        self.resetState()
                    }
                } else {
                    self.hasRestoredForIdle = false
                    if self.suppressedStatusEvaluation == status {
                        self.suppressedStatusEvaluation = nil
                    } else {
                        self.scheduleEvaluation(metrics: self.batteryService.metrics)
                    }
                }
            }
        }
    }

    private static func waitForMetricsChange(on batteryService: BatteryService) async {
        let gate = ContinuationGate()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                gate.store(continuation)
                withObservationTracking {
                    _ = batteryService.metrics
                } onChange: {
                    Task { @MainActor in
                        gate.resume()
                    }
                }
            }
        } onCancel: {
            gate.resume()
        }
    }

    private func updateSchedulerState() {
        let shouldRun = Defaults[.enableAutomaticCalibration] && Defaults[.calibrationStatus] == .idle
        if shouldRun {
            guard schedulerTask == nil else { return }
            schedulerTask = Task { [weak self] in
                while !Task.isCancelled {
                    self?.checkSchedule()
                    do {
                        try await Task.sleep(for: .seconds(60))
                    } catch {
                        break
                    }
                }
            }
        } else {
            schedulerTask?.cancel()
            schedulerTask = nil
        }
    }

    func startCalibration() {
        guard Defaults[.calibrationStatus] == .idle else { return }
        logger.info("Starting battery calibration cycle manually")
        hasRestoredForIdle = false
        lastRestingStepApplyDate = nil
        lastStepApplyDate = nil
        lastAppliedStatus = nil
        suppressedStatusEvaluation = .discharging
        Defaults[.calibrationStatus] = .discharging
        scheduleEvaluation(metrics: batteryService.metrics)
    }

    func cancelCalibration() {
        guard Defaults[.calibrationStatus] != .idle else { return }
        logger.info("Canceling battery calibration cycle")
        resetState()
    }

    func stop() {
        metricsObservation?.cancel()
        metricsObservation = nil
        statusObservation?.cancel()
        statusObservation = nil
        schedulerTask?.cancel()
        schedulerTask = nil
        evaluationTask?.cancel()
        evaluationTask = nil
        restoreTask?.cancel()
        restoreTask = nil
    }

    deinit {
        metricsObservation?.cancel()
        statusObservation?.cancel()
        schedulerTask?.cancel()
        evaluationTask?.cancel()
        restoreTask?.cancel()
    }

    private func resetState() {
        hasRestoredForIdle = true
        lastRestingStepApplyDate = nil
        lastStepApplyDate = nil
        lastAppliedStatus = nil
        suppressedStatusEvaluation = nil
        if Defaults[.calibrationStatus] != .idle {
            Defaults[.calibrationStatus] = .idle
        }
        Defaults[.calibrationStepStartTime] = nil
        evaluationTask?.cancel()
        evaluationTask = nil
        restoreTask?.cancel()
        restoreTask = Task { [weak self] in
            guard let self else { return }
            // Do not wipe a manual override if the user switched into one (which sets calibrationStatus = .idle).
            guard !self.chargeManager.hasActiveOverride else { return }
            do {
                try await self.batteryService.cancelOverride()
                guard !Task.isCancelled, !self.chargeManager.hasActiveOverride else { return }
                self.chargeManager.forceSyncSettings() // Resync defaults to daemon
                self.batteryService.scheduleSinglePoll()
            } catch {
                self.logger.error("Failed to restore state after calibration: \(error.localizedDescription)")
            }
        }
    }

    private func finishCalibration() {
        logger.info("Battery calibration cycle completed successfully")
        Defaults[.lastCalibrationDate] = Date()
        resetState()
    }

    private func scheduleEvaluation(metrics: BatteryMetrics) {
        let status = Defaults[.calibrationStatus]
        guard status != .idle else { return }

        evaluationTask?.cancel()
        evaluationTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.evaluateCalibrationState(status: status, metrics: metrics)
        }
    }

    private func evaluateCalibrationState(status: CalibrationStatus, metrics: BatteryMetrics) async {
        do {
            switch status {
            case .discharging:
                let batteryPercentage = Defaults[.useHardwarePercentage] ? metrics.hardwareBatteryPercentage : metrics.batteryPercentage
                // Production: 15%
                if batteryPercentage <= 15 {
                    logger.info("Discharge step complete. Moving to charging step.")
                    try await batteryService.enablePowerAdapter()
                    try await batteryService.chargeToFull()
                    if Defaults[.manageMagSafeLED] {
                        try await batteryService.manageMagsafeLED(target: Defaults[.chargingMagSafeLEDState])
                    }
                    lastAppliedStatus = .charging
                    lastStepApplyDate = Date()
                    suppressedStatusEvaluation = .charging
                    Defaults[.calibrationStatus] = .charging
                    batteryService.scheduleSinglePoll()
                } else {
                    let now = Date()
                    let shouldApply = lastAppliedStatus != .discharging ||
                        lastStepApplyDate == nil ||
                        now.timeIntervalSince(lastStepApplyDate ?? .distantPast) >= 30
                    if shouldApply {
                        // Ensure it's discharging
                        try await batteryService.disablePowerAdapter()
                        if Defaults[.manageMagSafeLED] {
                            try await batteryService.manageMagsafeLED(target: Defaults[.dischargingMagSafeLEDState])
                        }
                        let isTransition = lastAppliedStatus != .discharging
                        lastAppliedStatus = .discharging
                        lastStepApplyDate = now
                        if isTransition {
                            batteryService.scheduleSinglePoll()
                        }
                    }
                }
            case .charging:
                let batteryPercentage = Defaults[.useHardwarePercentage] ? metrics.hardwareBatteryPercentage : metrics.batteryPercentage
                // Production: 100%
                if batteryPercentage >= 100 {
                    logger.info("Charging step complete. Moving to resting step.")
                    // Keep it resting at 100% using adapter power
                    try await batteryService.disableCharging()
                    if Defaults[.manageMagSafeLED] {
                        try await batteryService.manageMagsafeLED(target: Defaults[.pausedMagSafeLEDState])
                    }
                    let now = Date()
                    lastRestingStepApplyDate = now
                    lastAppliedStatus = .resting
                    lastStepApplyDate = now
                    suppressedStatusEvaluation = .resting
                    Defaults[.calibrationStepStartTime] = now
                    Defaults[.calibrationStatus] = .resting
                    batteryService.scheduleSinglePoll()
                } else {
                    let now = Date()
                    let shouldApply = lastAppliedStatus != .charging ||
                        lastStepApplyDate == nil ||
                        now.timeIntervalSince(lastStepApplyDate ?? .distantPast) >= 30
                    if shouldApply {
                        // Ensure it's charging
                        try await batteryService.chargeToFull()
                        if Defaults[.manageMagSafeLED] {
                            try await batteryService.manageMagsafeLED(target: Defaults[.chargingMagSafeLEDState])
                        }
                        let isTransition = lastAppliedStatus != .charging
                        lastAppliedStatus = .charging
                        lastStepApplyDate = now
                        if isTransition {
                            batteryService.scheduleSinglePoll()
                        }
                    }
                }
            case .resting:
                guard let startTime = Defaults[.calibrationStepStartTime] else {
                    Defaults[.calibrationStepStartTime] = Date()
                    return
                }
                // Production: 120 mins (2 hours)
                let now = Date()
                let elapsedMinutes = now.timeIntervalSince(startTime) / 60
                if elapsedMinutes >= 120.0 {
                    finishCalibration()
                } else if lastRestingStepApplyDate == nil || now.timeIntervalSince(lastRestingStepApplyDate ?? .distantPast) >= 60 {
                    lastRestingStepApplyDate = now
                    // Keep it resting and use adapter power
                    try await batteryService.disableCharging()
                    if Defaults[.manageMagSafeLED] {
                        try await batteryService.manageMagsafeLED(target: Defaults[.pausedMagSafeLEDState])
                    }
                }
            case .idle:
                break
            }
        } catch is CancellationError {
            return
        } catch {
            logger.error("Failed to execute calibration step: \(error.localizedDescription)")
        }
    }

    private nonisolated final class ContinuationGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var alreadyResumed = false

        func store(_ continuation: CheckedContinuation<Void, Never>) {
            lock.lock()
            if alreadyResumed {
                lock.unlock()
                continuation.resume()
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func resume() {
            lock.lock()
            guard !alreadyResumed else {
                lock.unlock()
                return
            }
            alreadyResumed = true
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume()
        }
    }

    private func checkSchedule() {
        guard Defaults[.enableAutomaticCalibration] else { return }
        guard Defaults[.calibrationStatus] == .idle else { return }

        let now = Date()

        if let snoozeUntil = Defaults[.calibrationSnoozeUntil], now < snoozeUntil {
            return
        }

        let intervalDays = Defaults[.calibrationIntervalDays]
        let targetTime = Defaults[.calibrationTimeOfDay]

        // If never calibrated, consider it ready immediately when time matches
        let lastDate = Defaults[.lastCalibrationDate] ?? .distantPast

        let calendar = Calendar.current
        let daysSince = calendar.dateComponents([.day], from: lastDate, to: now).day ?? 0

        if daysSince >= intervalDays {
            let currentHour = calendar.component(.hour, from: now)
            let currentMinute = calendar.component(.minute, from: now)
            let targetHour = calendar.component(.hour, from: targetTime)
            let targetMinute = calendar.component(.minute, from: targetTime)

            // Allow triggering within a 5-minute window if we missed it or are at the time
            if currentHour == targetHour, currentMinute >= targetMinute, currentMinute < targetMinute + 5 {
                logger.info("Automatic calibration schedule triggered. Requesting user permission.")
                // Bump snooze by 5 minutes so we don't spam them within the window if they ignore it
                Defaults[.calibrationSnoozeUntil] = now.addingTimeInterval(300)

                requestCalibrationPermission()
            }
        }
    }

    private func requestCalibrationPermission() {
        guard !isPresentingPermissionAlert else { return }
        isPresentingPermissionAlert = true

        Task { @MainActor [weak self] in
            defer { self?.isPresentingPermissionAlert = false }
            guard let self else { return }

            let alert = NSAlert()
            alert.icon = NSImage(named: "AppIcon")
            alert.messageText = String(localized: "Battery Calibration Due")
            let percentText = 15.formattedPercentage
            alert.informativeText = String(
                localized: "It's time for your scheduled battery calibration. This will discharge your Mac to \(percentText) before recharging."
            )
            alert.alertStyle = .informational
            alert.addButton(withTitle: String(localized: "Start Now"))
            alert.addButton(withTitle: String(localized: "Snooze (1 Day)"))

            alert.window.level = .screenSaver
            alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            NSApp.activate(ignoringOtherApps: true)
            NSSound.beep()

            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                self.startCalibration()
            } else if response == .alertSecondButtonReturn {
                Defaults[.calibrationSnoozeUntil] = Calendar.current.date(
                    byAdding: .day,
                    value: 1,
                    to: Date()
                )
            }
        }
    }
}
