import Dispatch
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import notify
import os.log
import smc_power

@MainActor
enum ChargingPowerEvents {
    enum ChargingMode {
        case standard
        case toLimit
        case toFull
        case forceDischarge
    }

    static var chargingMode = ChargingMode.standard
    private static var sailingLatch = SailingLatch()
    private static var powerToken: Int32 = NOTIFY_TOKEN_INVALID
    private static var percentToken: Int32 = NOTIFY_TOKEN_INVALID
    private static var isRunning = false

    /// Width of the bounce band above `limit` before the macOS 15.8 discharge-only fallback
    /// actively force-discharges. Wider = fewer AC adapter on/off cycles, wider swing around the limit.
    private static let dischargeOnlyDeadbandPercent = 5

    /// Deadband to prevent micro-charging cycles (e.g. bouncing between 85% and 86%) when automatic discharge is enabled.
    private static let microChargeDeadbandPercent: UInt8 = 1

    private static let logger = ChargingHelperLog(category: "ChargingPowerEvents")

    static func start() {
        guard !isRunning else { return }
        isRunning = true

        let powerStatus = notify_register_dispatch(
            kIOPSNotifyPowerSource,
            &powerToken,
            DispatchQueue.main
        ) { _ in
            self.handlePowerEvent()
        }
        if powerStatus != NOTIFY_STATUS_OK {
            powerToken = NOTIFY_TOKEN_INVALID
            logger.error("Failed to register power source notification: \(powerStatus)")
        }

        let percentStatus = notify_register_dispatch(
            "com.apple.system.powersources.percent",
            &percentToken,
            DispatchQueue.main
        ) { _ in
            self.handlePercentEvent()
        }
        if percentStatus != NOTIFY_STATUS_OK {
            percentToken = NOTIFY_TOKEN_INVALID
            logger.error("Failed to register battery percent notification: \(percentStatus)")
        }

        let callback: IOServiceInterestCallback = { _, _, messageType, messageArgument in
            if messageType == PowerEvents.kIOMessageCanSystemSleep ||
                messageType == PowerEvents.kIOMessageSystemWillSleep
            {
                IOAllowPowerChange(
                    PowerEvents.root_port,
                    Int(bitPattern: messageArgument)
                )
            } else if messageType == PowerEvents.kIOMessageSystemHasPoweredOn {
                Task { @MainActor in
                    ChargingPowerEvents.wakeFromSleep()
                }
            }
        }

        let success = PowerEvents.register(callback: callback)
        guard success else {
            logger.error("Error registering system power event")
            stop()
            ChargingPowerState.restoreDefaults()
            ChargingHelperLogger.flush()
            exit(-1)
        }

        handlePowerEvent()
    }

    static func wakeFromSleep() {
        guard isRunning else { return }
        // Force evaluation on wake
        _ = evaluateState()
    }

    static func stop() {
        guard isRunning else { return }
        isRunning = false
        chargingMode = .standard
        sailingLatch.reset()
        if notify_is_valid_token(powerToken) {
            notify_cancel(powerToken)
        }
        powerToken = NOTIFY_TOKEN_INVALID
        if notify_is_valid_token(percentToken) {
            notify_cancel(percentToken)
        }
        percentToken = NOTIFY_TOKEN_INVALID
        PowerEvents.deregister()
    }

    static func chargeToLimit() -> (Bool, String?) {
        chargingMode = .toLimit
        return evaluateState(force: true)
    }

    static func chargeToFull() -> (Bool, String?) {
        chargingMode = .toFull
        return evaluateState(force: true)
    }

    static func disableCharging() -> (Bool, String?) {
        chargingMode = .standard
        return ChargingPowerState.disableCharging(force: true)
    }

    static func forceDischarge() -> (Bool, String?) {
        chargingMode = .forceDischarge
        return evaluateState(force: true)
    }

    static func cancelOverride() -> (Bool, String?) {
        chargingMode = .standard
        return evaluateState(force: true)
    }

    static func settingsChanged() -> (Bool, String?) {
        evaluateState()
    }

    private static func handlePowerEvent() {
        guard isRunning else { return }
        _ = evaluateState()
    }

    private static func handlePercentEvent() {
        guard isRunning else { return }
        _ = evaluateState()
    }

    @discardableResult
    static func evaluateState(force: Bool = false) -> (Bool, String?) {
        let (percent, _) = IOKitHelper.getPercentRemaining()

        defer {
            ChargingPowerState.syncMagSafeState(percent: percent)
        }

        let connected = IOKitHelper.isDrawingUnlimitedPower()

        // Release ownership before heat or discharge overrides can set a ceiling.
        // A simulated adapter disconnect during force discharge is still managed.
        if ChargingPowerState.nativeMode,
           !ChargingSettings.manageCharging ||
           (!connected && !ChargingPowerState.isPowerAdapterDisabled()) {
            chargingMode = .standard
            sailingLatch.reset()
            ChargingPowerState.heatProtectionActive = false
            let adapter = ChargingPowerState.enablePowerAdapter()
            let charging = ChargingPowerState.enableCharging()
            let restored = ChargingPowerState.releaseNativeLimit()
            if !restored.0 { return restored }
            return adapter.0 ? charging : adapter
        }

        // Heat Protection
        if ChargingSettings.enableHeatProtectionMode,
           let temp = IOKitHelper.getBatteryTemperature(),
           temp > Double(ChargingSettings.heatProtectionLimit)
        {
            ChargingPowerState.heatProtectionActive = true
            logger.info("Heat protection engaged (Temp: \(temp)°C)")

            if ChargingPowerState.nativeMode {
                // macOS 27: raise the PowerUI ceiling to (at least) current percent so the
                // firmware stops accepting charge now, without snapping below it into discharge.
                let result = ChargingPowerState.applyNativePauseCeiling(atLeast: Int(percent))
                guard result.0 else { return result }
                _ = ChargingPowerState.enablePowerAdapter(force: force)
                return ChargingPowerState.disableCharging(force: force)
            } else {
                // Legacy macOS 26: SMC inhibit
                _ = ChargingPowerState.enablePowerAdapter(force: force)
                return ChargingPowerState.disableCharging(force: force)
            }
        }
        ChargingPowerState.heatProtectionActive = false

        // Force Discharge
        if chargingMode == .forceDischarge {
            sailingLatch.reset()
            _ = ChargingPowerState.disableCharging(force: force)
            return ChargingPowerState.disablePowerAdapter(force: force)
        }

        // Charging Management Off
        if !ChargingSettings.manageCharging {
            sailingLatch.reset()
            _ = ChargingPowerState.enablePowerAdapter(force: force)
            return ChargingPowerState.enableCharging(force: force)
        }

        // Disconnected
        let limit = ChargingSettings.chargeLimit

        if !connected {
            chargingMode = .standard
            sailingLatch.reset()
            return ChargingPowerState.disableCharging(force: force)
        }

        // macOS 27 PowerUI path
        if ChargingPowerState.nativeMode {
            return evaluateStateNative(percent: percent, limit: limit, force: force)
        }
        
        if ChargingPowerState.dischargeOnlyFallback {
            return evaluateStateDischargeOnly(percent: percent, limit: limit, force: force)
        }

        // Legacy macOS 26 (inhibit-based — strictly restored)
        let sailingActive = ChargingSettings.sailingMode && chargingMode == .standard
        let sailingThreshold: UInt8? = sailingActive
            ? (limit >= ChargingSettings.sailingModeLimit ? limit - ChargingSettings.sailingModeLimit : 0)
            : nil
        let shouldPauseForSailing = sailingLatch.shouldPause(
            percent: percent,
            limit: limit,
            threshold: sailingThreshold,
            active: sailingActive
        )

        if percent >= limit {
            if chargingMode == .toFull, percent < 100 {
                _ = ChargingPowerState.enablePowerAdapter(force: force)
                return ChargingPowerState.enableCharging(force: force)
            } else {
                if ChargingSettings.automaticDischarge, percent > limit {
                    if ChargingPowerState.isPowerAdapterDisabled() || Int(percent) > Int(limit) + Int(microChargeDeadbandPercent) {
                        _ = ChargingPowerState.disablePowerAdapter(force: force)
                    } else {
                        _ = ChargingPowerState.enablePowerAdapter(force: force)
                    }
                } else {
                    _ = ChargingPowerState.enablePowerAdapter(force: force)
                }
                return ChargingPowerState.disableCharging(force: force)
            }
        } else {
            _ = ChargingPowerState.enablePowerAdapter(force: force)
            if shouldPauseForSailing {
                if ChargingPowerState.isChargingDisabled() {
                    ChargingPowerState.syncMagSafeState(percent: percent)
                    return (true, nil)
                }
                return ChargingPowerState.disableCharging(force: force)
            }
            return ChargingPowerState.enableCharging(force: force)
        }
    }

    // MARK: - macOS 27 PowerUI evaluation

    private static func powerUISailingThreshold(limit: UInt8, session: NativeChargeSession) -> Int? {
        guard ChargingSettings.sailingMode else { return nil }
        let raw = Int(limit) - Int(ChargingSettings.sailingModeLimit)
        guard let threshold = session.nearestLimit(atOrBelow: raw), threshold >= 80,
              threshold < Int(limit) else { return nil }
        return threshold
    }

    // MARK: - macOS 27 (PowerUI)
    @discardableResult
    private static func evaluateStateNative(percent: UInt8, limit: UInt8, force: Bool) -> (Bool, String?) {
        guard let session = ChargingPowerState.nativeSession else {
            return (false, "nativeSession unexpectedly nil")
        }

        let sailingActive = ChargingSettings.sailingMode && chargingMode == .standard
        let sailingThreshold = sailingActive
            ? powerUISailingThreshold(limit: limit, session: session).map(UInt8.init)
            : nil
        let shouldPauseForSailing = sailingLatch.shouldPause(
            percent: percent,
            limit: limit,
            threshold: sailingThreshold,
            active: sailingActive
        )

        if percent >= limit {
            if chargingMode == .toFull, percent < 100 {
                let result = ChargingPowerState.applyNativeLimit(100)
                guard result.0 else { return result }
                _ = ChargingPowerState.enablePowerAdapter(force: force)
                return ChargingPowerState.enableCharging(force: force)
            } else {
                // If they specifically ask for forced discharge, use it — disablePowerAdapter
                // sets its own ceiling (the configured limit itself, the real discharge target).
                // Otherwise, just raise the ceiling to avoid discharge, without ever setting it
                // BELOW the current percentage (which would make the firmware actively discharge).
                if ChargingSettings.automaticDischarge, percent > limit {
                    if ChargingPowerState.isPowerAdapterDisabled() || Int(percent) > Int(limit) + Int(microChargeDeadbandPercent) {
                        let result = ChargingPowerState.disablePowerAdapter(force: force)
                        guard result.0 else { return result }
                    } else {
                        // Inside deadband (e.g. 86). Quietly set native limit to the target limit
                        // so firmware handles the 1% overshoot. We do not call enablePowerAdapter()
                        // to avoid snapping the ceiling up to 90%, since powerDisabled is already false.
                        let result = ChargingPowerState.applyNativeLimit(Int(limit))
                        guard result.0 else { return result }
                    }
                } else {
                    let result = ChargingPowerState.applyNativePauseCeiling(atLeast: Int(percent))
                    guard result.0 else { return result }
                    _ = ChargingPowerState.enablePowerAdapter(force: force)
                }
                return ChargingPowerState.disableCharging(force: force)
            }
        } else if shouldPauseForSailing {
            // Sailing zone
            // Raise the ceiling to (at least) current percent to pause charging without draining
            let result = ChargingPowerState.applyNativePauseCeiling(atLeast: Int(percent))
            guard result.0 else { return result }
            _ = ChargingPowerState.enablePowerAdapter(force: force)
            if ChargingPowerState.isChargingDisabled() {
                ChargingPowerState.syncMagSafeState(percent: percent)
                return (true, nil)
            }
            return ChargingPowerState.disableCharging(force: force)
        } else {
            // Below threshold, sailing off, or climbing to limit before latching: charge to limit
            let result = ChargingPowerState.applyNativeLimit(Int(limit))
            guard result.0 else { return result }
            _ = ChargingPowerState.enablePowerAdapter(force: force)
            return ChargingPowerState.enableCharging(force: force)
        }
    }
    
    // MARK: - macOS 15.8 Fallback
    
    @discardableResult
    private static func evaluateStateDischargeOnly(percent: UInt8, limit: UInt8, force: Bool) -> (Bool, String?) {
        if chargingMode == .toFull && percent < 100 {
            _ = ChargingPowerState.enablePowerAdapter(force: force)
            return (true, nil)
        }
        
        // On macOS 27 without PowerUI, pausing is physically impossible. 
        // We must bounce between the limit and an upper trigger threshold.
        // We do not discharge down to sailing threshold because it forces a deep physical battery drain.
        if percent >= limit {
            if ChargingSettings.automaticDischarge {
                let triggerLimit = min(100, Int(limit) + dischargeOnlyDeadbandPercent)
                if Int(percent) > triggerLimit {
                    _ = ChargingPowerState.disablePowerAdapter(force: force)
                } else if percent < limit {
                    _ = ChargingPowerState.enablePowerAdapter(force: force)
                } else {
                    // Inside deadband (e.g. 85-86): maintain current state
                    if force {
                        if ChargingPowerState.isPowerAdapterDisabled() {
                            _ = ChargingPowerState.disablePowerAdapter(force: true)
                        } else {
                            _ = ChargingPowerState.enablePowerAdapter(force: true)
                        }
                    }
                }
            } else {
                _ = ChargingPowerState.enablePowerAdapter(force: force)
            }
            return (true, nil)
        } else {
            _ = ChargingPowerState.enablePowerAdapter(force: force)
            return (true, nil)
        }
    }
}

@MainActor
enum PowerEvents {
    private static func err_system(_ x: UInt32) -> UInt32 {
        return (x & 0x3F) << 26
    }

    private static func err_sub(_ x: UInt32) -> UInt32 {
        return (x & 0xFFF) << 14
    }

    private static let sys_iokit = err_system(0x38)
    private static let sub_iokit_common = err_sub(0)
    private static func iokit_common_msg(_ message: UInt32) -> UInt32 {
        return sys_iokit | sub_iokit_common | message
    }

    static let kIOMessageCanSystemSleep = iokit_common_msg(0x270)
    static let kIOMessageSystemWillSleep = iokit_common_msg(0x280)
    static let kIOMessageSystemHasPoweredOn = iokit_common_msg(0x300)

    private static var notifyPortRef: IONotificationPortRef?
    private static var notifierObject: io_object_t = IO_OBJECT_NULL
    private(set) static var root_port: io_connect_t = IO_OBJECT_NULL

    static func register(callback: @escaping IOServiceInterestCallback) -> Bool {
        if root_port != IO_OBJECT_NULL || notifyPortRef != nil || notifierObject != IO_OBJECT_NULL {
            deregister()
        }

        root_port = IORegisterForSystemPower(
            nil,
            &notifyPortRef,
            callback,
            &notifierObject
        )
        guard root_port != IO_OBJECT_NULL, let notifyPortRef else {
            if notifierObject != IO_OBJECT_NULL {
                IODeregisterForSystemPower(&notifierObject)
                notifierObject = IO_OBJECT_NULL
            }
            if let notifyPortRef {
                IONotificationPortDestroy(notifyPortRef)
                self.notifyPortRef = nil
            }
            if root_port != IO_OBJECT_NULL {
                IOServiceClose(root_port)
                root_port = IO_OBJECT_NULL
            }
            return false
        }

        IONotificationPortSetDispatchQueue(
            notifyPortRef,
            DispatchQueue.main
        )

        return true
    }

    static func deregister() {
        if notifierObject != IO_OBJECT_NULL {
            IODeregisterForSystemPower(&notifierObject)
            notifierObject = IO_OBJECT_NULL
        }
        if root_port != IO_OBJECT_NULL {
            IOServiceClose(root_port)
            root_port = IO_OBJECT_NULL
        }
        if let notifyPortRef {
            IONotificationPortDestroy(notifyPortRef)
            self.notifyPortRef = nil
        }
    }
}
