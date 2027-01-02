import AppKit
import Foundation
import Security
import smc_power

enum ShortcutSigning {
    case teamSigned, noTeamID, unknown

    init(teamIdentifier: String?) {
        self = teamIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? .teamSigned : .noTeamID
    }

    static let current: Self = {
        var runningCode: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySelf([], &runningCode) == errSecSuccess, let runningCode,
              SecCodeCopyStaticCode(runningCode, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, flags, &information) == errSecSuccess,
              let information else { return .unknown }

        let teamIdentifier = (information as NSDictionary)[kSecCodeInfoTeamIdentifier] as? String
        return Self(teamIdentifier: teamIdentifier)
    }()
}

@MainActor
struct ShortcutSetup {
    enum Failure: Identifiable {
        case copy, openEditor

        var id: Self { self }

        var message: LocalizedStringResource {
            switch self {
            case .copy:
                "Couldn’t copy the URL. Select the URL and copy it manually."
            case .openEditor:
                "URL copied. Couldn’t open Shortcuts. Create a shortcut manually in Shortcuts."
            }
        }
    }

    var copy: (String) -> Bool = { text in
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
    var open: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    func prepare(_ urlString: String, createShortcut: Bool) -> Failure? {
        guard copy(urlString) else { return .copy }
        if createShortcut {
            guard let editor = URL(string: "shortcuts://create-shortcut"), open(editor) else {
                return .openEditor
            }
        }
        return nil
    }
}

struct ShortcutItem: Identifiable {
    var id: String { urlString }
    let title: LocalizedStringResource
    let description: LocalizedStringResource
    let urlString: String

    static let batteryStatus = ShortcutItem(
        title: "Get Battery Status",
        description: "Show battery details in a notification. This URL returns no value to Shortcuts.",
        urlString: "stasis://status"
    )

    @MainActor
    static func calibrationNotice(for capabilities: DeviceCapabilities) -> LocalizedStringResource? {
        if capabilities.nativeMode {
            return "Battery calibration is unavailable while this Mac uses native charge limits."
        }
        if !CalibrationShortcut.supportsCalibration(capabilities) {
            return "Battery calibration is not supported on this device."
        }
        return nil
    }

    @MainActor
    static func available(
        for capabilities: DeviceCapabilities,
        chargeLimit: Int,
        calibrationInProgress: Bool = false
    ) -> [Self] {
        var items = [batteryStatus]
        let supportsCalibration = CalibrationShortcut.supportsCalibration(capabilities)
        if supportsCalibration {
            items.append(ShortcutItem(
                title: "Start Battery Calibration",
                description: "Start a full battery calibration cycle in Stasis.",
                urlString: "stasis://calibrate?action=start"
            ))
        }

        if supportsCalibration || calibrationInProgress {
            items.append(ShortcutItem(
                title: "Cancel Battery Calibration",
                description: "Cancel an ongoing battery calibration cycle.",
                urlString: "stasis://calibrate?action=cancel"
            ))
        }

        items.append(contentsOf: [
            ShortcutItem(
                title: "Open Dashboard",
                description: "Open the main Stasis dashboard and settings window.",
                urlString: "stasis://dashboard"
            ),
            ShortcutItem(
                title: "Open Menu Bar Dialog",
                description: "Open the Stasis menu bar dropdown dialog from anywhere.",
                urlString: "stasis://menu"
            )
        ])

        if capabilities.chargingControl || capabilities.adapterControl {
            items.append(ShortcutItem(
                title: "Set Charge Limit",
                description: "Set the maximum battery charging limit in Stasis.",
                urlString: "stasis://charge-limit?value=80"
            ))
            items.append(ShortcutItem(
                title: "Disable sleep while discharging",
                description: "Prevent sleep while discharging and turn on charge management.",
                urlString: "stasis://sleep-while-discharging?enable=true"
            ))
        }

        let canPauseCharging = capabilities.chargingControl && (capabilities.nativeMode || !capabilities.dischargeOnlyFallback)
        if canPauseCharging && (!capabilities.nativeMode || chargeLimit > 80) {
            items.append(contentsOf: [
                ShortcutItem(
                    title: "Toggle Sailing Mode",
                    description: "Enable or disable Sailing Mode (allow battery to discharge naturally before recharging).",
                    urlString: "stasis://sailing?enable=true"
                ),
                ShortcutItem(
                    title: "Set Sailing Mode Range",
                    description: "Automatically resume charging when the battery drops below the threshold relative to your charge limit.",
                    urlString: "stasis://sailing-limit?value=5"
                )
            ])
        }

        if capabilities.hasMagSafe && capabilities.magsafeLEDControl {
            items.append(ShortcutItem(
                title: "Toggle MagSafe LED Control",
                description: "Enable or disable custom MagSafe LED color indication.",
                urlString: "stasis://magsafe-led?enable=true"
            ))
        }

        if !capabilities.nativeMode && capabilities.adapterControl {
            items.append(ShortcutItem(
                title: "Toggle Force Discharge",
                description: "Enable or disable force discharging the battery while plugged into AC power.",
                urlString: "stasis://force-discharge?enable=true"
            ))
        }

        if !capabilities.nativeMode && capabilities.chargingControl {
            items.append(ShortcutItem(
                title: "Toggle Top-Up to 100 percent",
                description: "Temporarily override the limit and charge to 100 percent (or cancel Top-Up).",
                urlString: "stasis://topup?enable=true"
            ))
        }

        if !capabilities.nativeMode && canPauseCharging {
            items.append(contentsOf: [
                ShortcutItem(
                    title: "Toggle Heat Protection",
                    description: "Enable or disable Heat Protection Mode.",
                    urlString: "stasis://heat-protection?enable=true"
                ),
                ShortcutItem(
                    title: "Set Heat Protection Threshold",
                    description: "Set the temperature threshold for Heat Protection Mode (30°C to 50°C).",
                    urlString: "stasis://heat-protection-limit?value=35"
                )
            ])
        }

        return items
    }
}
