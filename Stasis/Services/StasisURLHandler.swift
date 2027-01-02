import AppKit
import Defaults
import Foundation
import smc_power
import UserNotifications

enum StasisURLCommand: Equatable {
    case dashboard, menu, status, chargeLimit, topUp, sailing, sailingLimit, forceDischarge
    case startCalibration, cancelCalibration, heatProtection, sleepWhileDischarging, heatLimit, magSafeLED
    case unknown

    init(name: String, queryItems: [URLQueryItem]) {
        switch name.lowercased() {
        case "dashboard", "open-dashboard", "settings": self = .dashboard
        case "menu", "open-menu", "menubar", "dialog": self = .menu
        case "status", "battery-status", "battery": self = .status
        case "charge-limit", "set-charge-limit", "limit": self = .chargeLimit
        case "topup", "toggle-top-up": self = .topUp
        case "sailing", "toggle-sailing-mode", "sailing-mode": self = .sailing
        case "sailing-limit", "set-sailing-mode-limit": self = .sailingLimit
        case "force-discharge", "toggle-force-discharge": self = .forceDischarge
        case "calibrate", "calibration", "start-calibration":
            let actions = queryItems.filter { $0.name.lowercased() == "action" }
            if actions.isEmpty && name.lowercased() == "start-calibration" {
                self = .startCalibration
                return
            }
            guard actions.count == 1, let action = actions.first?.value?.lowercased() else {
                self = .unknown
                return
            }
            switch action {
            case "start": self = .startCalibration
            case "cancel", "stop": self = .cancelCalibration
            default: self = .unknown
            }
        case "cancel-calibration": self = .cancelCalibration
        case "heat-protection", "toggle-heat-protection": self = .heatProtection
        case "sleep-while-discharging", "toggle-sleep-while-discharging": self = .sleepWhileDischarging
        case "heat-protection-limit", "set-heat-protection-limit", "heat-limit": self = .heatLimit
        case "magsafe-led", "toggle-magsafe-led": self = .magSafeLED
        default: self = .unknown
        }
    }

    func unavailableReason(
        nativeMode: Bool, chargeLimit: Int, dischargeOnlyFallback: Bool = false, disabling: Bool = false
    ) -> LocalizedStringResource? {
        if disabling && (self == .sailing || self == .heatProtection) { return nil }
        if dischargeOnlyFallback {
            switch self {
            case .sailing, .sailingLimit, .heatProtection, .heatLimit:
                return "Charging control is not supported on this device."
            default: break
            }
        }
        guard nativeMode else { return nil }

        let feature: LocalizedStringResource
        switch self {
        case .topUp: feature = "Charge Limit Override"
        case .forceDischarge: feature = "Force Discharge"
        case .heatProtection, .heatLimit: feature = "Heat Protection"
        case .sailing where chargeLimit <= 80, .sailingLimit where chargeLimit <= 80:
            feature = "Sailing Mode with a Charge Limit of \(chargeLimit.formattedPercentage)"
        default: return nil
        }
        return CustomIntentError.unsupportedOnOS(feature).localizedStringResource
    }
}

@MainActor
final class StasisURLHandler: NSObject, UNUserNotificationCenterDelegate {
    static let shared = StasisURLHandler()

    override private init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent _: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
    
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }

    @discardableResult
    func handleURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "stasis" else {
            return false
        }

        let name = (url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).lowercased()
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems ?? []
        let command = StasisURLCommand(name: name, queryItems: queryItems)
        if command == .cancelCalibration {
            CalibrationShortcut.cancelPendingStarts()
        }

        Task { [request = CalibrationShortcut()] in
            await executeURLCommand(command, name: name, queryItems: queryItems, request: request)
        }
        return true
    }

    private func executeURLCommand(
        _ command: StasisURLCommand, name: String, queryItems: [URLQueryItem], request: CalibrationShortcut
    ) async {
        guard let appDelegate = AppDelegate.shared,
              let (batteryService, chargeManager, viewModel, calibrationManager) = await appDelegate.ensureServicesReady()
        else {
            showNotification(title: String(localized: "Stasis Error"), message: String(localized: "Stasis background services are not running or ready."))
            return
        }

        let capabilities = batteryService.deviceCapabilities
        let chargeLimit = Defaults[.chargeLimit]
        let params = Dictionary(queryItems.compactMap { item -> (String, String)? in
            guard let val = item.value else { return nil }
            return (item.name.lowercased(), val)
        }, uniquingKeysWith: { $1 })

        func getBoolParam(key: String, defaultValue: Bool) -> Bool {
            if let val = params[key]?.lowercased() {
                return val == "true" || val == "1" || val == "yes"
            }
            return !defaultValue // toggle if omitted
        }

        func getIntParam(key: String, fallback: Int) -> Int {
            if let str = params[key], let val = Int(str) {
                return val
            }
            return fallback
        }

        let disabling: Bool
        switch command {
        case .sailing: disabling = !getBoolParam(key: "enable", defaultValue: Defaults[.sailingMode])
        case .heatProtection: disabling = !getBoolParam(key: "enable", defaultValue: Defaults[.enableHeatProtectionMode])
        default: disabling = false
        }
        if let reason = command.unavailableReason(
            nativeMode: capabilities.nativeMode, chargeLimit: chargeLimit,
            dischargeOnlyFallback: capabilities.dischargeOnlyFallback, disabling: disabling
        ) {
            showNotification(title: String(localized: "Stasis Error"), message: String(localized: reason))
            return
        }

        switch command {
        case .dashboard:
            appDelegate.showSettingsWindow()
            NSApp.activate(ignoringOtherApps: true)

        case .menu:
            appDelegate.openMenuBarMenu()
            showNotification(title: String(localized: "Stasis Menu"), message: String(localized: "Stasis menu bar dialog opened."))

        case .status:
            await GetBatteryStatusIntent.waitForInitialMetrics(on: batteryService)
            guard batteryService.metrics.hasPowerSourceData else {
                showNotification(title: String(localized: "Stasis Error"), message: String(localized: "Stasis background services are not running or ready."))
                return
            }
            let percentage = viewModel.displayPercentage
            let chargingMode = viewModel.chargingMode
            let limit = Defaults[.chargeLimit]
            let isSailing = Defaults[.sailingMode]
            let healthText = viewModel.batteryHealthText
            let tempText = viewModel.batteryTemperatureText

            var modeText = ""
            switch chargingMode {
            case .charging:
                modeText = String(localized: "Charging")
            case .discharging:
                modeText = String(localized: "On Battery")
            case .pluggedIn:
                if isSailing {
                    modeText = String(localized: "Sailing Mode (\(limit.formattedPercentage))")
                } else {
                    modeText = String(localized: "On Hold (\(limit.formattedPercentage))")
                }
            }

            let batteryWatts = abs(viewModel.batteryPower)
            let statusString = String(localized: "\(percentage.formattedPercentage) (\(modeText)) • \(String(format: "%.1fW", batteryWatts)) • Health: \(healthText) • Temp: \(tempText)")
            showNotification(title: String(localized: "Stasis Battery Status"), message: statusString)

        case .chargeLimit:
            let targetValue = getIntParam(key: "value", fallback: Defaults[.chargeLimit])
            let clampedLimit = min(max(targetValue, 50), 100)
            Defaults[.chargeLimit] = clampedLimit
            Defaults[.manageCharging] = true
            chargeManager.forceSyncSettings()
            showNotification(title: String(localized: "Stasis Charge Limit"), message: String(localized: "Charge limit set to \(clampedLimit.formattedPercentage) (Managed Charging enabled)."))

        case .topUp:
            let targetState = getBoolParam(key: "enable", defaultValue: chargeManager.chargeLimitOverrideActive)
            if chargeManager.chargeLimitOverrideActive != targetState {
                chargeManager.toggleChargeLimitOverride()
            }
            let message = targetState ? String(localized: "Top-Up to 100 percent started.") : String(localized: "Top-Up to 100 percent cancelled.")
            showNotification(title: String(localized: "Stasis Top-Up"), message: message)

        case .sailing:
            let enable = !disabling
            Defaults[.sailingMode] = enable
            chargeManager.forceSyncSettings()
            let message = enable ? String(localized: "Sailing Mode enabled.") : String(localized: "Sailing Mode disabled.")
            showNotification(title: String(localized: "Stasis Sailing Mode"), message: message)

        case .sailingLimit:
            let targetValue = getIntParam(key: "value", fallback: Defaults[.sailingModeLimit])
            let maximum = capabilities.nativeMode ? min(chargeLimit - 80, 20) : 20
            let clamped = min(max(targetValue, 5), maximum)
            Defaults[.sailingModeLimit] = clamped
            showNotification(title: String(localized: "Stasis Sailing Mode Range"), message: String(localized: "Sailing drop percentage set to \(clamped)% below limit."))

        case .forceDischarge:
            let targetState = getBoolParam(key: "enable", defaultValue: chargeManager.forceDischargeActive)
            if chargeManager.forceDischargeActive != targetState {
                chargeManager.toggleForceDischarge()
            }
            let message = targetState ? String(localized: "Force Discharge started.") : String(localized: "Force Discharge stopped.")
            showNotification(title: String(localized: "Stasis Force Discharge"), message: message)

        case .startCalibration:
            do {
                try await request.start(
                    batteryService: batteryService, chargeManager: chargeManager, calibrationManager: calibrationManager
                )
            } catch {
                showNotification(title: String(localized: "Stasis Error"), message: String(localized: error.localizedStringResource))
                return
            }
            showNotification(title: String(localized: "Stasis Battery Calibration"), message: String(localized: "Calibration cycle started."))

        case .cancelCalibration:
            calibrationManager.cancelCalibration()
            showNotification(title: String(localized: "Stasis Battery Calibration"), message: String(localized: "Calibration cycle cancelled."))

        case .heatProtection:
            let enable = !disabling
            Defaults[.enableHeatProtectionMode] = enable
            if !capabilities.nativeMode && !capabilities.dischargeOnlyFallback {
                Defaults[.manageCharging] = true
            }
            chargeManager.forceSyncSettings()
            let message = enable ? String(localized: "Heat Protection Mode enabled.") : String(localized: "Heat Protection Mode disabled.")
            showNotification(title: String(localized: "Stasis Heat Protection"), message: message)

        case .sleepWhileDischarging:
            let enable = getBoolParam(key: "enable", defaultValue: Defaults[.disableSleepWhileDischarging])
            Defaults[.disableSleepWhileDischarging] = enable
            Defaults[.manageCharging] = true
            chargeManager.forceSyncSettings()
            let message = enable ? String(localized: "Sleep while discharging disabled.") : String(localized: "Sleep while discharging enabled.")
            showNotification(title: String(localized: "Stasis Sleep Prevention"), message: message)

        case .heatLimit:
            let targetValue = getIntParam(key: "value", fallback: Defaults[.heatProtectionLimit])
            let clamped = min(max(targetValue, 30), 50)
            Defaults[.heatProtectionLimit] = clamped
            showNotification(title: String(localized: "Stasis Heat Protection Threshold"), message: String(localized: "Heat Protection threshold set to \(clamped)°C."))

        case .magSafeLED:
            let enable = getBoolParam(key: "enable", defaultValue: Defaults[.manageMagSafeLED])
            Defaults[.manageMagSafeLED] = enable
            Defaults[.manageCharging] = true
            chargeManager.forceSyncSettings()
            let message = enable ? String(localized: "MagSafe LED custom control enabled.") : String(localized: "MagSafe LED custom control disabled.")
            showNotification(title: String(localized: "Stasis MagSafe LED"), message: message)

        case .unknown:
            showNotification(title: String(localized: "Stasis URL Scheme"), message: String(localized: "Unknown Stasis command: stasis://\(name)"))
        }
    }

    private func showNotification(title: String, message: String) {
        let deliver: @Sendable () -> Void = {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = message
            content.sound = .default
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request)
        }

        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    if granted {
                        deliver()
                    }
                }
            case .authorized, .provisional:
                deliver()
            default:
                break
            }
        }
    }
}
