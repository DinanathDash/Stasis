import Foundation
import os.log

@MainActor
enum ChargingSettings {
    private static let defaults = UserDefaults.standard
    private static let logger = ChargingHelperLog(category: "ChargingSettings")

    static var manageCharging: Bool {
        get { defaults.bool(forKey: "manageCharging") }
        set { defaults.set(newValue, forKey: "manageCharging") }
    }

    static var disableSleepUntilChargeLimit: Bool {
        get { defaults.bool(forKey: "disableSleepUntilChargeLimit") }
        set { defaults.set(newValue, forKey: "disableSleepUntilChargeLimit") }
    }

    static var disableSleepWhileDischarging: Bool {
        get { defaults.bool(forKey: "disableSleepWhileDischarging") }
        set { defaults.set(newValue, forKey: "disableSleepWhileDischarging") }
    }

    static var chargeLimit: UInt8 {
        get {
            let val = defaults.integer(forKey: "chargeLimit")
            let requested = val > 0 ? max(50, min(100, val)) : 80
            // A saved target may predate native mode. Use the same supported
            // ceiling for event comparisons, sailing and firmware writes.
            if let session = ChargingPowerState.nativeSession {
                return UInt8(ChargingPowerState.snapToPowerUI(requested, session: session))
            }
            return UInt8(requested)
        }
        set { defaults.set(newValue, forKey: "chargeLimit") }
    }

    static var sailingMode: Bool {
        get { defaults.bool(forKey: "sailingMode") }
        set { defaults.set(newValue, forKey: "sailingMode") }
    }

    static var sailingModeLimit: UInt8 {
        get {
            let val = defaults.integer(forKey: "sailingModeLimit")
            return val > 0 ? UInt8(clamping: max(1, min(100, val))) : 5
        }
        set { defaults.set(newValue, forKey: "sailingModeLimit") }
    }

    static var automaticDischarge: Bool {
        get { defaults.bool(forKey: "automaticDischarge") }
        set { defaults.set(newValue, forKey: "automaticDischarge") }
    }

    static var enableHeatProtectionMode: Bool {
        get { defaults.bool(forKey: "enableHeatProtectionMode") }
        set { defaults.set(newValue, forKey: "enableHeatProtectionMode") }
    }

    static var heatProtectionLimit: Int {
        get {
            let val = defaults.integer(forKey: "heatProtectionLimit")
            return val > 0 ? val : 35
        }
        set { defaults.set(newValue, forKey: "heatProtectionLimit") }
    }

    static var manageMagSafeLED: Bool {
        get { defaults.bool(forKey: "manageMagSafeLED") }
        set { defaults.set(newValue, forKey: "manageMagSafeLED") }
    }

    static var chargingMagSafeLEDState: UInt8 {
        get {
            let val = defaults.integer(forKey: "chargingMagSafeLEDState")
            return val > 0 ? UInt8(clamping: val) : 4 // 4 is Orange
        }
        set { defaults.set(newValue, forKey: "chargingMagSafeLEDState") }
    }

    static var pausedMagSafeLEDState: UInt8 {
        get {
            let val = defaults.integer(forKey: "pausedMagSafeLEDState")
            return val > 0 ? UInt8(clamping: val) : 3 // 3 is Green
        }
        set { defaults.set(newValue, forKey: "pausedMagSafeLEDState") }
    }

    static var dischargingMagSafeLEDState: UInt8 {
        get {
            let val = defaults.integer(forKey: "dischargingMagSafeLEDState")
            return val > 0 ? UInt8(clamping: val) : 3 // 3 is Green
        }
        set { defaults.set(newValue, forKey: "dischargingMagSafeLEDState") }
    }

    static var heatProtectionMagSafeLEDState: UInt8 {
        get {
            let val = defaults.integer(forKey: "heatProtectionMagSafeLEDState")
            return val > 0 ? UInt8(clamping: val) : 6 // 6 is blinkOrangeSlow
        }
        set { defaults.set(newValue, forKey: "heatProtectionMagSafeLEDState") }
    }

    static func getSettings() -> [String: NSObject & Sendable] {
        return [
            "manageCharging": manageCharging as NSNumber,
            "chargeLimit": chargeLimit as NSNumber,
            "sailingMode": sailingMode as NSNumber,
            "sailingModeLimit": sailingModeLimit as NSNumber,
            "automaticDischarge": automaticDischarge as NSNumber,
            "enableHeatProtectionMode": enableHeatProtectionMode as NSNumber,
            "heatProtectionLimit": heatProtectionLimit as NSNumber,
            "disableSleepUntilChargeLimit": disableSleepUntilChargeLimit as NSNumber,
            "disableSleepWhileDischarging": disableSleepWhileDischarging as NSNumber,
            "manageMagSafeLED": manageMagSafeLED as NSNumber,
            "chargingMagSafeLEDState": chargingMagSafeLEDState as NSNumber,
            "pausedMagSafeLEDState": pausedMagSafeLEDState as NSNumber,
            "dischargingMagSafeLEDState": dischargingMagSafeLEDState as NSNumber,
            "heatProtectionMagSafeLEDState": heatProtectionMagSafeLEDState as NSNumber,
        ]
    }

    static func setSettings(settings: [String: Any]) {
        for (key, value) in settings {
            switch key {
            case "manageCharging":
                manageCharging = value as? Bool ?? manageCharging
            case "chargeLimit":
                if let intVal = value as? Int {
                    chargeLimit = UInt8(clamping: max(50, min(100, intVal)))
                }
            case "sailingMode":
                sailingMode = value as? Bool ?? sailingMode
            case "sailingModeLimit":
                if let intVal = value as? Int {
                    sailingModeLimit = UInt8(clamping: max(1, min(100, intVal)))
                }
            case "automaticDischarge":
                automaticDischarge = value as? Bool ?? automaticDischarge
            case "enableHeatProtectionMode":
                enableHeatProtectionMode = value as? Bool ?? enableHeatProtectionMode
            case "heatProtectionLimit":
                if let intVal = value as? Int {
                    heatProtectionLimit = max(20, min(60, intVal))
                }
            case "disableSleepUntilChargeLimit":
                disableSleepUntilChargeLimit = value as? Bool ?? disableSleepUntilChargeLimit
            case "disableSleepWhileDischarging":
                disableSleepWhileDischarging = value as? Bool ?? disableSleepWhileDischarging
            case "manageMagSafeLED":
                manageMagSafeLED = value as? Bool ?? manageMagSafeLED
            case "chargingMagSafeLEDState":
                if let intVal = value as? Int {
                    chargingMagSafeLEDState = UInt8(clamping: intVal)
                }
            case "pausedMagSafeLEDState":
                if let intVal = value as? Int {
                    pausedMagSafeLEDState = UInt8(clamping: intVal)
                }
            case "dischargingMagSafeLEDState":
                if let intVal = value as? Int {
                    dischargingMagSafeLEDState = UInt8(clamping: intVal)
                }
            case "heatProtectionMagSafeLEDState":
                if let intVal = value as? Int {
                    heatProtectionMagSafeLEDState = UInt8(clamping: intVal)
                }
            default:
                logger.warning("Unknown setting key: \(key)")
            }
        }

        _ = CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        logger.info("Settings updated via XPC (CFPreferencesAppSynchronize)")
    }
}
