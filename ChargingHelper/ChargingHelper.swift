import Foundation
import os.log
import smc_power

private enum Constants {
    static let subsystem = "com.dinanathdash.stasis.charging-helper"
}

final class ChargingHelper: NSObject, ChargingHelperProtocol, @unchecked Sendable {
    private let logger = ChargingHelperLog(category: "ChargingHelper")

    private let battery: SMCBattery
    private let adapter: SMCAdapter

    init(battery: SMCBattery, adapter: SMCAdapter) {
        self.battery = battery
        self.adapter = adapter
        super.init()
        Task { @MainActor in
            ChargingPowerState.initialize(battery: battery, adapter: adapter)
            ChargingPowerEvents.start()
        }

        logger.info(
            "Initialized (charging=\(battery.capabilities.inhibitChargeControl), nativeLimit=\(battery.capabilities.nativeChargeLimitControl), discharge=\(battery.capabilities.forceDischargeControl), magSafe=\(adapter.capabilities.magSafeControl))"
        )
    }

    func ping(reply: @escaping @Sendable (Bool) -> Void) {
        reply(true)
    }

    func getCapabilities(reply: @escaping @Sendable (Bool, Bool, Bool, Bool, Bool) -> Void) {
        Task { @MainActor in
            let powerUIAvailable = ChargingPowerState.nativeMode || ((try? PowerUIChargeBackend()) != nil)
            // chargingControl is true if we can stop charging — either via legacy inhibit OR native CHLT (macOS 27+)
            let chargingControl = battery.capabilities.inhibitChargeControl || battery.capabilities.nativeChargeLimitControl || powerUIAvailable
            let adapterControl = battery.capabilities.forceDischargeControl
            let hasMagSafe = adapter.capabilities.magSafeControl
            let magsafeLEDControl = adapter.capabilities.magSafeControl
            reply(chargingControl, adapterControl, hasMagSafe, magsafeLEDControl, powerUIAvailable)
        }
    }

    func setSettings(settings: [String: NSObject & Sendable], reply: @escaping @Sendable (Bool, String?) -> Void) {
        Task { @MainActor in
            ChargingSettings.setSettings(settings: settings)
            ChargingPowerState.syncSleepState()
            let result = ChargingPowerEvents.settingsChanged()
            reply(result.0, result.1)
        }
    }

    func getSettings(reply: @escaping @Sendable ([String: NSObject & Sendable]) -> Void) {
        Task { @MainActor in
            reply(ChargingSettings.getSettings())
        }
    }

    func chargeToLimit(reply: @escaping @Sendable (Bool, String?) -> Void) {
        Task { @MainActor in
            let (success, errorMessage) = ChargingPowerEvents.chargeToLimit()
            reply(success, errorMessage)
        }
    }

    func chargeToFull(reply: @escaping @Sendable (Bool, String?) -> Void) {
        Task { @MainActor in
            let (success, errorMessage) = ChargingPowerEvents.chargeToFull()
            reply(success, errorMessage)
        }
    }

    func disableCharging(reply: @escaping @Sendable (Bool, String?) -> Void) {
        Task { @MainActor in
            let (success, errorMessage) = ChargingPowerEvents.disableCharging()
            reply(success, errorMessage)
        }
    }

    func disablePowerAdapter(reply: @escaping @Sendable (Bool, String?) -> Void) {
        Task { @MainActor in
            let (success, errorMessage) = ChargingPowerEvents.forceDischarge()
            reply(success, errorMessage)
        }
    }

    func enablePowerAdapter(reply: @escaping @Sendable (Bool, String?) -> Void) {
        Task { @MainActor in
            let (success, errorMessage) = ChargingPowerState.enablePowerAdapter(force: true)
            reply(success, errorMessage)
        }
    }

    func manageMagsafeLED(target: UInt8, reply: @escaping @Sendable (Bool, String?) -> Void) {
        Task { @MainActor in
            let success = ChargingPowerState.manageMagsafeLED(target: target)
            reply(success, nil)
        }
    }

    func cancelOverride(reply: @escaping @Sendable (Bool, String?) -> Void) {
        Task { @MainActor in
            let (success, errorMessage) = ChargingPowerEvents.cancelOverride()
            reply(success, errorMessage)
        }
    }

    func resetToDefaults(reply: @escaping @Sendable (Bool, String?) -> Void) {
        Task { @MainActor in
            UserDefaults.standard.removeObject(forKey: "manageCharging")
            UserDefaults.standard.synchronize()
            ChargingPowerEvents.chargingMode = .standard
            let result = ChargingPowerState.restoreDefaults()
            reply(result.0, result.1)
        }
    }

    func setLowPowerMode(enabled: Bool, reply: @escaping @Sendable (Bool, String?) -> Void) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-a", "lowpowermode", enabled ? "1" : "0"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let stateLock = NSLock()
        final class ReplyState: @unchecked Sendable {
            var completed = false
            var timeoutItem: DispatchWorkItem?
        }
        let state = ReplyState()

        @Sendable func finish(_ success: Bool, _ error: String?) {
            stateLock.lock()
            guard !state.completed else {
                stateLock.unlock()
                return
            }
            state.completed = true
            let item = state.timeoutItem
            state.timeoutItem = nil
            stateLock.unlock()

            item?.cancel()
            reply(success, error)
        }

        process.terminationHandler = { finishedProcess in
            if finishedProcess.terminationStatus == 0 {
                finish(true, nil)
            } else {
                finish(false, "pmset failed with status \(finishedProcess.terminationStatus)")
            }
        }

        let timeout = DispatchWorkItem {
            if process.isRunning {
                process.terminate()
            }
            finish(false, "pmset timed out")
        }
        stateLock.lock()
        state.timeoutItem = timeout
        stateLock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: timeout)

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            finish(false, error.localizedDescription)
        }
    }
}
