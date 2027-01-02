import AppIntents
import Defaults
import Foundation
import smc_power

@MainActor
struct CalibrationShortcut {
    private static var cancellationGeneration: UInt = 0
    private let generation = CalibrationShortcut.cancellationGeneration

    static func cancelPendingStarts() {
        cancellationGeneration &+= 1
    }

    func canStart(hasActiveOverride: Bool, isIdle: Bool) -> Bool {
        generation == Self.cancellationGeneration && !Task.isCancelled && !hasActiveOverride && isIdle
    }

    static func supportsCalibration(_ capabilities: DeviceCapabilities) -> Bool {
        // The discharge stage cuts adapter power and the rest stage requires charge inhibition.
        !capabilities.nativeMode && capabilities.adapterControl &&
            capabilities.chargingControl && !capabilities.dischargeOnlyFallback
    }

    static func hasReading(
        _ metrics: BatteryMetrics,
        useHardwarePercentage: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        // IOKit refreshes at least every two seconds. Allow a missed refresh and timer leeway.
        guard metrics.hasPowerSourceData, let sampleTime = metrics.powerSampleTime,
              (0...5).contains(now - sampleTime) else { return false }
        let percentage = useHardwarePercentage ? metrics.hardwareBatteryPercentage : metrics.batteryPercentage
        return (1...100).contains(percentage)
    }

    func start(
        batteryService: BatteryService, chargeManager: ChargeManager, calibrationManager: CalibrationManager
    ) async throws(CustomIntentError) {
        let capabilities = batteryService.deviceCapabilities
        guard Self.supportsCalibration(capabilities) else {
            if capabilities.nativeMode {
                throw .unsupportedOnOS("Battery Calibration")
            }
            throw .calibrationUnavailable
        }

        func stillEligible() -> Bool {
            canStart(hasActiveOverride: chargeManager.hasActiveOverride, isIdle: Defaults[.calibrationStatus] == .idle)
        }

        guard stillEligible() else { throw .stasisNotReady }
        await GetBatteryStatusIntent.waitForInitialMetrics(on: batteryService)
        // Calibration would otherwise treat the initial zero as a completed discharge.
        guard stillEligible(),
              Self.hasReading(batteryService.metrics, useHardwarePercentage: Defaults[.useHardwarePercentage]) else {
            throw .stasisNotReady
        }
        calibrationManager.startCalibration()
    }
}

struct StartCalibrationIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Battery Calibration"
    static let description = IntentDescription("Start a battery calibration cycle in Stasis.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let request = CalibrationShortcut()
        guard let appDelegate = AppDelegate.shared,
              let (batteryService, chargeManager, _, calibrationManager) = await appDelegate.ensureServicesReady()
        else {
            throw CustomIntentError.stasisNotReady
        }

        try await request.start(
            batteryService: batteryService, chargeManager: chargeManager, calibrationManager: calibrationManager
        )
        let message = "Battery calibration cycle started."
        return .result(value: message, dialog: "\(message)")
    }
}
