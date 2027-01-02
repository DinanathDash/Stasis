import Defaults
import os.log
import ServiceManagement
import smc_power
import SwiftUI

struct ChargingSettingsView: View {
    @Default(.manageCharging) var manageCharging
    @Default(.chargeLimit) var chargeLimit
    @Default(.sailingMode) var sailingMode
    @Default(.sailingModeLimit) var sailingModeLimit
    @Default(.automaticDischarge) var automaticDischarge
    @Default(.disableSleepUntilChargeLimit) var disableSleepUntilChargeLimit
    @Default(.disableSleepWhileDischarging) var disableSleepWhileDischarging
    @Default(.enableHeatProtectionMode) var enableHeatProtectionMode
    @Default(.heatProtectionLimit) var heatProtectionLimit
    @Default(.manageMagSafeLED) var manageMagSafeLED
    @Default(.heatProtectionMagSafeLEDState) var heatProtectionMagSafeLEDState
    @Default(.chargingMagSafeLEDState) var chargingMagSafeLEDState
    @Default(.pausedMagSafeLEDState) var pausedMagSafeLEDState
    @Default(.dischargingMagSafeLEDState) var dischargingMagSafeLEDState

    // Calibration settings
    @Default(.enableAutomaticCalibration) var enableAutomaticCalibration
    @Default(.calibrationIntervalDays) var calibrationIntervalDays
    @Default(.calibrationTimeOfDay) var calibrationTimeOfDay
    @Default(.calibrationStatus) var calibrationStatus
    @Default(.lastCalibrationDate) var lastCalibrationDate

    @Environment(ChargeManager.self) private var chargeManager
    @State private var helperManager = ChargingHelperManager.shared

    private let capabilities: DeviceCapabilities
    private let scrollRequest: SettingsScrollRequest?

    private let logger = StasisLog(category: "ChargingSettingsView")

    init(capabilities: DeviceCapabilities, scrollRequest: SettingsScrollRequest? = nil) {
        self.capabilities = capabilities
        self.scrollRequest = scrollRequest
    }

    private var hasChargingControl: Bool {
        capabilities.chargingControl
    }

    private var hasAdapterControl: Bool {
        capabilities.adapterControl
    }

    private var hasMagSafe: Bool {
        capabilities.hasMagSafe
    }

    private var hasAnyControl: Bool {
        hasChargingControl || hasAdapterControl
    }

    private var sailingResumePercentage: Int {
        (capabilities.effectiveChargeLimit(chargeLimit) ?? chargeLimit) - sailingModeLimit
    }

    private var nativeThresholds: [Int] {
        capabilities.nativeSailingDrops(for: chargeLimit)
    }

    private func clampedSailingModeLimit() -> Int {
        guard capabilities.nativeMode else { return min(max(sailingModeLimit, 1), 20) }
        return nativeThresholds.last { $0 <= sailingModeLimit } ?? nativeThresholds.first ?? 5
    }

    @State private var enteredLimit = ""

    private func chargeLimitSlider(_ choices: [Int]) -> some View {
        let selection = Binding<Double>(
            get: {
                let target = capabilities.effectiveChargeLimit(chargeLimit) ?? chargeLimit
                return Double(choices.firstIndex(of: target) ?? 0)
            },
            set: { position in
                let index = Int(position.rounded())
                guard choices.indices.contains(index) else { return }
                chargeLimit = choices[index]
            }
        )
        return Slider(value: selection, in: 0...Double(choices.count - 1), step: 1)
    }

    @ViewBuilder private var chargeLimitControl: some View {
        let choices = capabilities.chargeLimits
        let draft = Int(enteredLimit)
        let valid = draft.map { choices.contains($0) } ?? false
        if choices.count > 1 {
            LabeledContent("Charge limit") {
                HStack(spacing: 8) {
                    chargeLimitSlider(choices)
                    TextField("Charge limit", text: $enteredLimit)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 46)
                        .onSubmit { commitLimit() }
                        .onExitCommand { enteredLimit = String(chargeLimit) }
                    Text(verbatim: NumberFormatter().percentSymbol ?? "%")
                    Button("Apply") { commitLimit() }
                        .disabled(!valid || draft == chargeLimit)
                }
            }
            .onAppear { enteredLimit = String(chargeLimit) }
            .onChange(of: chargeLimit) { _, value in enteredLimit = String(value) }

            HStack {
                Text("Available limits: \(PercentageFormatter.supportedLimits(choices))")
                if !capabilities.nativeMode {
                    Spacer()
                    Text("Steps of \(1.formattedPercentage)")
                }
            }
            .foregroundStyle(.secondary)
            if let effective = capabilities.effectiveChargeLimit(chargeLimit) {
                if effective != chargeLimit || !valid {
                    Text("Unsupported limit. Current target: \(effective.formattedPercentage)")
                        .foregroundStyle(.orange)
                } else if draft != chargeLimit {
                    Text("Current target: \(effective.formattedPercentage)")
                        .foregroundStyle(.secondary)
                }
            }
            if !helperManager.isInstalled || chargeManager.daemonSyncError {
                Text("Daemon Error - Settings Not Synced").foregroundStyle(.orange)
            }
        } else {
            Text("Charge management is not supported on this device.")
        }
    }

    private func commitLimit() {
        guard let value = Int(enteredLimit), capabilities.chargeLimits.contains(value) else { return }
        chargeLimit = value
        enteredLimit = String(value)
    }

    private func reclampSailingModeLimitIfNeeded() {
        guard sailingMode else { return }
        let clamped = clampedSailingModeLimit()
        if clamped != sailingModeLimit {
            sailingModeLimit = clamped
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section {
                Toggle(
                    "Manage charging",
                    isOn: Binding(
                        get: { manageCharging },
                        set: { newValue in
                            toggleManageCharging(newValue)
                        }
                    )
                )
                .disabled(!hasAnyControl && !manageCharging)

                if helperManager.helperStatus == .requiresApproval {
                    LabeledContent {
                        HStack {
                            Button("Open Settings") {
                                SMAppService.openSystemSettingsLoginItems()
                            }
                            Button("Check Again") {
                                checkApprovalStatus()
                            }
                        }
                    } label: {
                        Text(
                            "Approve Stasis in System Settings \u{2192} Login Items to continue."
                        )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                }

                if manageCharging {
                    chargeLimitControl
                }
            } header: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Charge Management")
                    Text(
                        "Limit the maximum charge level to extend battery lifespan."
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            } footer: {
                if !hasAnyControl {
                    Text("Charge management is not supported on this device.")
                } else if manageCharging && !capabilities.nativeMode {
                    Text(
                        "For reliable charge management, ensure that \"Optimize Battery Charging\" is disabled and Apple's native Charge Limit is exactly at **\(100.formattedPercentage)** in **System Settings → Battery**."
                    )
                }
            }
            .id(SettingsSectionID.chargingManagement)

            if manageCharging {
                Section {
                    Toggle("Automatic discharge", isOn: $automaticDischarge)
                        .disabled(!hasAdapterControl)
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Discharge")
                        Text(
                            "Discharge the battery to your charge limit when plugged in above the target level."
                        )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                } footer: {
                    if !hasAdapterControl {
                        Text("Adapter control is not supported on this device.")
                    } else if capabilities.dischargeOnlyFallback && !automaticDischarge {
                        Text("Your Mac's firmware can't pause charging directly on this macOS version. Turn on Automatic Discharge, or your charge limit won't be enforced.")
                    }
                }
                .id(SettingsSectionID.chargingDischarge)

                Section {
                    Toggle(
                        "Disable sleep until charge limit",
                        isOn: $disableSleepUntilChargeLimit
                    )
                    Toggle(
                        "Disable sleep while discharging",
                        isOn: $disableSleepWhileDischarging
                    )
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sleep Prevention")
                        Text(
                            "Prevent your Mac from sleeping while charging or discharging. This enables Clamshell Mode while discharging."
                        )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                }
                .id(SettingsSectionID.chargingSleepPrevention)

                if capabilities.nativeMode && nativeThresholds.isEmpty {
                    Section {
                        Text("Sailing mode requires a charge limit above 80% on this device.")
                            .foregroundStyle(.secondary)
                    } header: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sailing Mode")
                            Text("Automatically resume charging when the battery drops below the threshold relative to your charge limit.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .id(SettingsSectionID.chargingSailingMode)
                } else {
                    Section {
                        Toggle("Enable sailing mode", isOn: $sailingMode)
                            .disabled(!hasChargingControl)

                        if sailingMode {
                            LabeledContent {
                                HStack(spacing: 8) {
                                    if capabilities.nativeMode {
                                        Picker("Threshold below limit", selection: $sailingModeLimit) {
                                            ForEach(nativeThresholds, id: \.self) { value in
                                                Text(value.formattedPercentage).tag(value)
                                            }
                                        }.labelsHidden()
                                    } else {
                                        Slider(
                                            value: Binding(
                                                get: { Double(clampedSailingModeLimit()) },
                                                set: { sailingModeLimit = Int($0) }
                                            ),
                                            in: 1.0 ... 20.0,
                                            step: 1.0
                                        )
                                        Text(sailingModeLimit.formattedPercentage)
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                            .frame(width: 40, alignment: .trailing)
                                    }
                                }
                            } label: {
                                Text("Threshold below limit")
                            }

                            LabeledContent("Charging resumes at") {
                                Text(sailingResumePercentage.formattedPercentage)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sailing Mode")
                            Text(
                                "Automatically resume charging when the battery drops below the threshold relative to your charge limit."
                            )
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        }
                    } footer: {
                        if !hasChargingControl {
                            Text(
                                "Charging control is not supported on this device."
                            )
                        }
                    }
                    .id(SettingsSectionID.chargingSailingMode)
                }

                Section {
                    Toggle(
                        "Enable heat protection",
                        isOn: $enableHeatProtectionMode
                    )
                    .disabled(!hasChargingControl)

                    if enableHeatProtectionMode {
                        LabeledContent {
                            HStack(spacing: 8) {
                                Slider(
                                    value: Binding(
                                        get: { Double(heatProtectionLimit) },
                                        set: { heatProtectionLimit = Int($0) }
                                    ),
                                    in: 30 ... 50,
                                    step: 1
                                )
                                Text("\(heatProtectionLimit)°C")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .frame(width: 40, alignment: .trailing)
                            }
                        } label: {
                            Text("Temperature limit")
                        }
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Heat Protection")
                        Text(
                            "Pause charging when the battery temperature exceeds the threshold."
                        )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                } footer: {
                    if !hasChargingControl {
                        Text(
                            "Charging control is not supported on this device."
                        )
                    }
                }
                .id(SettingsSectionID.chargingHeatProtection)

                if hasMagSafe {
                    Section {
                        Toggle("Manage MagSafe LED", isOn: $manageMagSafeLED)
                            .disabled(!capabilities.magsafeLEDControl)

                        if manageMagSafeLED {
                            Picker(String(localized: "LED while charging"), selection: $chargingMagSafeLEDState) {
                                Text(String(localized: "Reset to System")).tag(MagSafeLEDState.reset)
                                Text(String(localized: "Off")).tag(MagSafeLEDState.off)
                                Text(String(localized: "Green")).tag(MagSafeLEDState.green)
                                Text(String(localized: "Orange")).tag(MagSafeLEDState.orange)
                                Text(String(localized: "Blinking Orange Slow")).tag(MagSafeLEDState.blinkOrangeSlow)
                                Text(String(localized: "Blinking Orange Fast")).tag(MagSafeLEDState.blinkOrangeFast)
                            }

                            Picker(String(localized: "LED when paused or limit reached"), selection: $pausedMagSafeLEDState) {
                                Text(String(localized: "Reset to System")).tag(MagSafeLEDState.reset)
                                Text(String(localized: "Off")).tag(MagSafeLEDState.off)
                                Text(String(localized: "Green")).tag(MagSafeLEDState.green)
                                Text(String(localized: "Orange")).tag(MagSafeLEDState.orange)
                                Text(String(localized: "Blinking Orange Slow")).tag(MagSafeLEDState.blinkOrangeSlow)
                                Text(String(localized: "Blinking Orange Fast")).tag(MagSafeLEDState.blinkOrangeFast)
                            }

                            Picker(String(localized: "LED while discharging"), selection: $dischargingMagSafeLEDState) {
                                Text(String(localized: "Reset to System")).tag(MagSafeLEDState.reset)
                                Text(String(localized: "Off")).tag(MagSafeLEDState.off)
                                Text(String(localized: "Green")).tag(MagSafeLEDState.green)
                                Text(String(localized: "Orange")).tag(MagSafeLEDState.orange)
                                Text(String(localized: "Blinking Orange Slow")).tag(MagSafeLEDState.blinkOrangeSlow)
                                Text(String(localized: "Blinking Orange Fast")).tag(MagSafeLEDState.blinkOrangeFast)
                            }

                            if enableHeatProtectionMode {
                                Picker(
                                    String(localized: "LED during heat protection"),
                                    selection: $heatProtectionMagSafeLEDState
                                ) {
                                    Text(String(localized: "Reset to System")).tag(MagSafeLEDState.reset)
                                    Text(String(localized: "Off")).tag(MagSafeLEDState.off)
                                    Text(String(localized: "Green")).tag(MagSafeLEDState.green)
                                    Text(String(localized: "Orange")).tag(MagSafeLEDState.orange)
                                    Text(String(localized: "Blinking Orange Slow")).tag(
                                        MagSafeLEDState.blinkOrangeSlow
                                    )
                                    Text(String(localized: "Blinking Orange Fast")).tag(
                                        MagSafeLEDState.blinkOrangeFast
                                    )
                                }
                            }
                        }
                    } header: {
                        Text("MagSafe LED Control")
                    } footer: {
                        if !capabilities.magsafeLEDControl {
                            Text(
                                "MagSafe LED control is not supported on this device."
                            )
                        } else if manageMagSafeLED {
                            Text(
                                String(localized: "Note: The slow and fast blinking speeds may appear identical on modern Macs due to hardware limitations.")
                            )
                        }
                    }
                    .id(SettingsSectionID.chargingMagSafeLED)
                }

                if !capabilities.nativeMode {
                    Section {
                        Toggle("Enable automatic calibration", isOn: $enableAutomaticCalibration)
                            .disabled(!hasAnyControl)

                        if enableAutomaticCalibration {
                            Picker("Interval", selection: Binding(
                                get: { self.calibrationIntervalDays },
                                set: { self.calibrationIntervalDays = $0 }
                            )) {
                                Text("Every 7 days").tag(7)
                                Text("Every 14 days").tag(14)
                                Text("Every 30 days").tag(30)
                                Text("Every 60 days").tag(60)
                            }

                            DatePicker("Time of Day", selection: Binding(
                                get: { self.calibrationTimeOfDay },
                                set: { self.calibrationTimeOfDay = $0 }
                            ), displayedComponents: .hourAndMinute)
                        }

                        LabeledContent("Status") {
                            switch calibrationStatus {
                            case .idle:
                                if let last = lastCalibrationDate {
                                    Text("Last calibrated on \(last.formatted(date: .abbreviated, time: .shortened))")
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("Never calibrated")
                                        .foregroundStyle(.secondary)
                                }
                            case .discharging:
                                Text("Discharging to \(15.formattedPercentage)...")
                                    .foregroundStyle(.orange)
                            case .charging:
                                Text("Charging to \(100.formattedPercentage)...")
                                    .foregroundStyle(.blue)
                            case .resting:
                                Text("Resting at \(100.formattedPercentage)...")
                                    .foregroundStyle(.green)
                            }
                        }

                        if calibrationStatus == .idle {
                            Button("Start Calibration Now") {
                                Defaults[.calibrationStatus] = .discharging
                            }
                            .disabled(!hasAnyControl)
                        } else {
                            Button("Cancel Calibration") {
                                Defaults[.calibrationStatus] = .idle
                            }
                            .foregroundStyle(.red)
                        }
                    } header: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Battery Calibration")
                            Text(
                                "Periodically run a full discharge and recharge cycle to maintain accurate battery capacity readings."
                            )
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        }
                    } footer: {
                        if !hasAnyControl {
                            Text(
                                "Battery calibration is not supported on this device."
                            )
                        }
                    }
                    .id(SettingsSectionID.chargingCalibration)
                }
            }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .scrollEdgeEffectStyleSoftIfAvailable()
            .settingsScrollSync(scrollRequest, using: proxy)
        }
        .animation(.default, value: manageCharging)
        .animation(.default, value: sailingMode)
        .animation(.default, value: enableHeatProtectionMode)
        .animation(.default, value: manageMagSafeLED)
        .animation(.default, value: helperManager.helperStatus)
        .onChange(of: chargeLimit) { _, _ in reclampSailingModeLimitIfNeeded() }
        .onChange(of: sailingMode) { _, _ in reclampSailingModeLimitIfNeeded() }
        .onAppear { reclampSailingModeLimitIfNeeded() }
    }

    private func toggleManageCharging(_ enabled: Bool) {
        do {
            if enabled {
                if !helperManager.isInstalled {
                    try helperManager.install()
                    if helperManager.helperStatus == .installed {
                        chargeManager.forceSyncSettings()
                    }
                }
                if helperManager.helperStatus == .installed {
                    manageCharging = true
                    Defaults[.launchAtLogin] = true
                    LaunchAtLoginService.shared.setLaunchAtLogin(true)
                } else if helperManager.helperStatus == .requiresApproval {
                    manageCharging = true
                }
            } else {
                // When turning off charge management, we just update the toggle.
                // The ChargeManager will automatically sync 'manageCharging = false' to the daemon,
                // which will reset SMC to defaults internally. We no longer uninstall the daemon here,
                // which prevents the "daemon not synced" error caused by tearing down the XPC connection.
                manageCharging = false
            }
        } catch {
            logger.error(
                "Failed to \(enabled ? "install" : "uninstall") charging helper: \(error)"
            )
            let title = enabled
                ? String(localized: "Failed to install charging helper")
                : String(localized: "Failed to uninstall charging helper")
            let msg = error.localizedDescription + "\n\n" + String(localized: "Tip: Check System Settings -> General -> Login Items. Ensure Stasis is allowed to run in the background. If it is already on, try toggling it off and on again.")
            NSAlert.show(title: title, message: msg, style: .warning)
        }
    }

    private func checkApprovalStatus() {
        helperManager.refreshStatus()
        if helperManager.helperStatus == .installed {
            do {
                try helperManager.install()
                if helperManager.helperStatus == .installed {
                    chargeManager.forceSyncSettings()
                }
            } catch {
                logger.error(
                    "Failed to install helper after approval: \(error)"
                )
            }
            manageCharging = true
            Defaults[.launchAtLogin] = true
            LaunchAtLoginService.shared.setLaunchAtLogin(true)

            NSAlert.show(
                title: String(localized: "Success"),
                message: String(localized: "Stasis background helper has been successfully approved and background charging is now active!")
            )
        } else {
            NSAlert.show(
                title: String(localized: "Approval Required"),
                message: String(localized: "Stasis has not been approved yet.\n\nPlease enable the toggle for Stasis under 'App Background Activity' in the Login Items settings. You may also want to ensure Stasis is added to 'Open at Login'."),
                style: .informational
            )
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}

#Preview {
    ChargingSettingsView(
        capabilities: DeviceCapabilities(
            chargingControl: true,
            adapterControl: true,
            hasMagSafe: true,
            magsafeLEDControl: true
        )
    )
}
