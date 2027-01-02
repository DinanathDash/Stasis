import AppKit
import Defaults
import Foundation
import IOKit.pwr_mgt
import Observation
import os.log
import ServiceManagement
import smc_power

@MainActor
@Observable
class ChargeManager {
    private let batteryService: BatteryService

    @ObservationIgnored private nonisolated(unsafe) var settingsObservation: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var syncTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var actionTask: Task<Void, Never>?
    private var actionGeneration: UInt64 = 0
    private var syncGeneration: UInt64 = 0

    private(set) var chargeLimitOverrideActive = false
    private(set) var forceDischargeActive = false
    private(set) var chargeToLimitActive = false
    private(set) var daemonSyncError = false
    private(set) var daemonError: String?
    private var hasShownDaemonErrorAlert = false

    var hasActiveOverride: Bool {
        chargeLimitOverrideActive || forceDischargeActive || chargeToLimitActive
    }

    private let logger = StasisLog(category: "ChargeManager")

    init(batteryService: BatteryService) {
        self.batteryService = batteryService
        startObservingSettings()
    }

    private func startObservingSettings() {
        settingsObservation = Task { [weak self] in
            for await _ in Defaults.updates(
                [
                    .manageCharging, .sailingMode, .automaticDischarge,
                    .enableHeatProtectionMode, .manageMagSafeLED,
                    .chargeLimit, .sailingModeLimit, .heatProtectionLimit,
                    .disableSleepUntilChargeLimit, .disableSleepWhileDischarging, .chargingMagSafeLEDState,
                    .pausedMagSafeLEDState, .dischargingMagSafeLEDState, .heatProtectionMagSafeLEDState,
                ],
                initial: true
            ) {
                guard let self, !Task.isCancelled else { return }
                self.syncSettingsToDaemon()
            }
        }
    }

    struct ChargeLimitRequestError: LocalizedError {
        let errorDescription: String?
    }

    func requestChargeLimit(_ value: Int?) throws -> String {
        let capabilities = batteryService.deviceCapabilities
        let choices = capabilities.chargeLimits
        guard !choices.isEmpty else {
            throw ChargeLimitRequestError(errorDescription: String(localized: "Charge management is not supported on this device."))
        }
        guard let value, choices.contains(value) else {
            let options = PercentageFormatter.supportedLimits(choices)
            throw ChargeLimitRequestError(errorDescription: String(localized: "Unsupported charge limit. Available limits: \(options)"))
        }
        guard !capabilities.dischargeOnlyFallback || Defaults[.automaticDischarge] else {
            throw ChargeLimitRequestError(errorDescription: String(localized: "Your Mac's firmware can't pause charging directly on this macOS version. Turn on Automatic Discharge, or your charge limit won't be enforced."))
        }
        Defaults[.chargeLimit] = value
        Defaults[.manageCharging] = true
        forceSyncSettings()
        return String(localized: "Requested a charge limit of \(value.formattedPercentage).")
    }

    func forceSyncSettings() {
        syncSettingsToDaemon()
    }

    private func syncSettingsToDaemon() {
        syncGeneration &+= 1
        let generation = syncGeneration
        syncTask?.cancel()
        syncTask = nil

        guard ChargingHelperManager.shared.isInstalled else {
            logger.info("Skipping sync: helper is not installed")
            daemonSyncError = true
            showDaemonErrorAlertIfNeeded()
            return
        }

        logger.info("Syncing settings to helper: manageCharging=\(Defaults[.manageCharging]), chargeLimit=\(Defaults[.chargeLimit])%, sailingMode=\(Defaults[.sailingMode])")

        let settings: [String: NSObject & Sendable] = [
            "manageCharging": Defaults[.manageCharging] as NSNumber,
            "chargeLimit": Defaults[.chargeLimit] as NSNumber,
            "sailingMode": Defaults[.sailingMode] as NSNumber,
            "sailingModeLimit": Defaults[.sailingModeLimit] as NSNumber,
            "automaticDischarge": Defaults[.automaticDischarge] as NSNumber,
            "enableHeatProtectionMode": Defaults[.enableHeatProtectionMode] as NSNumber,
            "heatProtectionLimit": Defaults[.heatProtectionLimit] as NSNumber,
            "disableSleepUntilChargeLimit": Defaults[.disableSleepUntilChargeLimit] as NSNumber,
            "disableSleepWhileDischarging": Defaults[.disableSleepWhileDischarging] as NSNumber,
            "manageMagSafeLED": Defaults[.manageMagSafeLED] as NSNumber,
            "chargingMagSafeLEDState": Defaults[.chargingMagSafeLEDState].rawValue as NSNumber,
            "pausedMagSafeLEDState": Defaults[.pausedMagSafeLEDState].rawValue as NSNumber,
            "dischargingMagSafeLEDState": Defaults[.dischargingMagSafeLEDState].rawValue as NSNumber,
            "heatProtectionMagSafeLEDState": Defaults[.heatProtectionMagSafeLEDState].rawValue as NSNumber,
        ]

        syncTask = Task { [weak self] in
            defer {
                if self?.syncGeneration == generation {
                    self?.syncTask = nil
                }
            }
            let maxRetries = 20
            for attempt in 1 ... maxRetries {
                guard let self, !Task.isCancelled else { return }
                do {
                    try await self.batteryService.setSettings(settings: settings)
                    guard !Task.isCancelled else { return }
                    self.logger.info("Successfully synced settings to daemon on attempt \(attempt)")
                    self.daemonSyncError = false
                    self.hasShownDaemonErrorAlert = false
                    // Once settings are synced, trigger a single poll to update UI immediately
                    self.batteryService.scheduleSinglePoll(delay: .milliseconds(500))
                    break
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self.logger.error("Failed to sync settings to daemon (attempt \(attempt)): \(error.localizedDescription)")
                    if attempt < maxRetries {
                        do {
                            try await Task.sleep(for: .milliseconds(500))
                        } catch {
                            return
                        }
                    } else {
                        self.daemonSyncError = true
                        self.showDaemonErrorAlertIfNeeded()
                    }
                }
            }
        }
    }

    private func showDaemonErrorAlertIfNeeded() {
        guard !hasShownDaemonErrorAlert else { return }
        hasShownDaemonErrorAlert = true

        Task { @MainActor in
            let alert = NSAlert()
            alert.icon = NSImage(named: "AppIcon")
            alert.messageText = String(localized: "Background Helper Disconnected")
            alert.informativeText = String(localized: "Stasis lost connection to its background helper. Please go to System Settings > General > Login Items, turn Stasis off and back on under 'Allow in the Background', and restart the app.")
            alert.alertStyle = .critical
            alert.addButton(withTitle: String(localized: "Open Settings"))
            alert.addButton(withTitle: String(localized: "Dismiss"))

            alert.window.level = .screenSaver
            alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            NSApp.activate(ignoringOtherApps: true)
            NSSound.beep()
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                SMAppService.openSystemSettingsLoginItems()
            }
        }
    }

    func toggleChargeLimitOverride() {
        chargeLimitOverrideActive.toggle()
        let targetState = chargeLimitOverrideActive
        logger.info("Toggling charge limit override (now \(targetState))")
        if targetState {
            forceDischargeActive = false
            chargeToLimitActive = false
            if Defaults[.calibrationStatus] != .idle {
                Defaults[.calibrationStatus] = .idle
            }
        }
        actionGeneration &+= 1
        let gen = actionGeneration
        actionTask?.cancel()
        actionTask = Task { [weak self] in
            guard let self else { return }
            do {
                if targetState {
                    try await self.batteryService.chargeToFull()
                } else {
                    try await self.batteryService.cancelOverride()
                    self.syncSettingsToDaemon()
                }
                guard !Task.isCancelled, self.actionGeneration == gen else { return }
                self.batteryService.scheduleSinglePoll()
                self.daemonError = nil
            } catch is CancellationError {
                return
            } catch {
                guard self.actionGeneration == gen else { return }
                self.logger.error("Failed to toggle charge limit override: \(error.localizedDescription)")
                self.daemonError = error.localizedDescription
                self.chargeLimitOverrideActive = !targetState // revert on failure
            }
        }
    }

    func toggleForceDischarge() {
        forceDischargeActive.toggle()
        let targetState = forceDischargeActive
        logger.info("Toggling force discharge (now \(targetState))")
        if targetState {
            chargeLimitOverrideActive = false
            chargeToLimitActive = false
            if Defaults[.calibrationStatus] != .idle {
                Defaults[.calibrationStatus] = .idle
            }
        }
        actionGeneration &+= 1
        let gen = actionGeneration
        actionTask?.cancel()
        actionTask = Task { [weak self] in
            guard let self else { return }
            do {
                if targetState {
                    try await self.batteryService.disablePowerAdapter()
                } else {
                    try await self.batteryService.cancelOverride()
                    self.syncSettingsToDaemon()
                }
                guard !Task.isCancelled, self.actionGeneration == gen else { return }
                self.batteryService.scheduleSinglePoll()
                self.daemonError = nil
            } catch is CancellationError {
                return
            } catch {
                guard self.actionGeneration == gen else { return }
                self.logger.error("Failed to toggle force discharge: \(error.localizedDescription)")
                self.daemonError = error.localizedDescription
                self.forceDischargeActive = !targetState // revert on failure
            }
        }
    }

    func toggleChargeToLimit() {
        chargeToLimitActive.toggle()
        let targetState = chargeToLimitActive
        logger.info("Toggling charge to limit (now \(targetState))")
        if targetState {
            chargeLimitOverrideActive = false
            forceDischargeActive = false
            if Defaults[.calibrationStatus] != .idle {
                Defaults[.calibrationStatus] = .idle
            }
        }
        actionGeneration &+= 1
        let gen = actionGeneration
        actionTask?.cancel()
        actionTask = Task { [weak self] in
            guard let self else { return }
            do {
                if targetState {
                    try await self.batteryService.chargeToLimit()
                } else {
                    try await self.batteryService.cancelOverride()
                    self.syncSettingsToDaemon()
                }
                guard !Task.isCancelled, self.actionGeneration == gen else { return }
                self.batteryService.scheduleSinglePoll()
                self.daemonError = nil
            } catch is CancellationError {
                return
            } catch {
                guard self.actionGeneration == gen else { return }
                self.logger.error("Failed to toggle charge to limit: \(error.localizedDescription)")
                self.daemonError = error.localizedDescription
                self.chargeToLimitActive = !targetState // revert on failure
            }
        }
    }

    func stop() {
        settingsObservation?.cancel()
        settingsObservation = nil
        syncTask?.cancel()
        syncTask = nil
        actionTask?.cancel()
        actionTask = nil
    }

    deinit {
        settingsObservation?.cancel()
        syncTask?.cancel()
        actionTask?.cancel()
    }
}
