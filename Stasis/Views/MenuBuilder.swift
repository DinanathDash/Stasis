import AppKit
import Defaults
import ServiceManagement
import SwiftUI

@MainActor
class MenuBuilder {
    private let viewModel: MenuViewModel
    private let settingsWindowController: SettingsWindowController

    init(
        viewModel: MenuViewModel,
        settingsWindowController: SettingsWindowController
    ) {
        self.viewModel = viewModel
        self.settingsWindowController = settingsWindowController
    }

    func buildMenu() -> NSMenu {
        let menu = NSMenu(title: "Stasis")
        populateMenu(menu)
        return menu
    }

    func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let mainInfoItem = createMenuItem(
            view: BatteryMainInfoView(viewModel: viewModel)
        )
        menu.addItem(mainInfoItem)

        let sections: [[NSMenuItem]] = [
            buildInfoSection(),
            buildPowerMetricsSection(),
            buildVisualizationSection(),
            buildHardwareSection(),
            buildEnergyImpactSection(),
        ]

        for section in sections where !section.isEmpty {
            menu.addItem(NSMenuItem.separator())
            for item in section {
                menu.addItem(item)
            }
        }

        if Self.shouldShowManageChargingToggle {
            menu.addItem(NSMenuItem.separator())
            menu.addItem(
                createMenuItem(
                    view: ManageChargingToggleView { [weak self] enabled in
                        self?.setManageCharging(enabled)
                    }
                )
            )
        }

        if viewModel.manageChargingEnabled, viewModel.adapterConnected {
            if Defaults[.showAdvancedChargingControls] {
                menu.addItem(NSMenuItem.separator())
                if !viewModel.nativeMode {
                    menu.addItem(createMenuItem(view: ChargeToLimitToggleView(viewModel: viewModel)))
                    menu.addItem(createMenuItem(view: ChargeLimitOverrideToggleView(viewModel: viewModel)))
                    menu.addItem(createMenuItem(view: ForceDischargeToggleView(viewModel: viewModel)))
                    menu.addItem(createMenuItem(view: BatteryCalibrationToggleView(viewModel: viewModel)))
                }
            }
        }

        menu.addItem(NSMenuItem.separator())

        let dashboardItem = NSMenuItem(
            title: String(localized: "Dashboard"),
            action: #selector(AppDelegate.showDashboardWindow),
            keyEquivalent: "d"
        )
        dashboardItem.target = AppDelegate.shared
        menu.addItem(dashboardItem)

        let settingsItem = NSMenuItem(
            title: String(localized: "Settings"),
            action: #selector(handleSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(
            title: String(localized: "Quit"),
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func buildInfoSection() -> [NSMenuItem] {
        var items: [NSMenuItem] = []

        if Defaults[.showPowerSource] {
            items.append(
                createInfoItem(
                    label: String(localized: "Power Source"),
                    keyPath: \.powerSourceText
                )
            )
        }
        if Defaults[.showTimeTillDischarge] {
            items.append(
                createInfoItem(
                    label: String(localized: "Time Remaining"),
                    keyPath: \.timeRemainingText
                )
            )
        }
        if Defaults[.showUptime] {
            items.append(createInfoItem(label: String(localized: "Uptime"), keyPath: \.uptimeText))
        }
        if Defaults[.showBatteryMode] {
            items.append(
                createInfoItem(
                    label: String(localized: "Battery Mode"),
                    keyPath: \.batteryModeText
                )
            )
        }
        if Defaults[.showBatteryTemperature] {
            items.append(
                createInfoItem(
                    label: String(localized: "Battery Temperature"),
                    keyPath: \.batteryTemperatureText
                )
            )
        }

        return items
    }

    private func buildPowerMetricsSection() -> [NSMenuItem] {
        var items: [NSMenuItem] = []

        if Defaults[.showInternalPower] {
            items.append(
                createInfoItem(
                    label: String(localized: "Battery"),
                    keyPath: \.internalInputText
                )
            )
        }
        if Defaults[.showExternalPower] {
            items.append(
                createInfoItem(
                    label: String(localized: "Adapter"),
                    keyPath: \.externalInputText
                )
            )
        }
        if Defaults[.showSessionEnergy], viewModel.shouldShowSessionEnergy {
            items.append(
                createInfoItem(
                    label: String(localized: "Session Energy"),
                    keyPath: \.sessionEnergyText
                )
            )
        }

        return items
    }

    private func buildVisualizationSection() -> [NSMenuItem] {
        var items: [NSMenuItem] = []

        if Defaults[.showPowerDistribution] {
            items.append(
                createMenuItem(
                    view: PowerSankeyViewWrapper(viewModel: viewModel)
                )
            )
            if shouldShowOutputPortsTextRow {
                items.append(
                    createInfoItem(
                        label: String(localized: "Output Ports"),
                        keyPath: \.outputPortDetailsText
                    )
                )
            }
        }

        return items
    }

    private var shouldShowOutputPortsTextRow: Bool {
        guard Defaults[.showOutputPortsText] else {
            return false
        }
        switch Defaults[.outputVisualizationMode] {
        case .off:
            return false
        case .powerOnly:
            return viewModel.adapterConnected
        case .batteryOnly:
            return !viewModel.adapterConnected
        case .always:
            return true
        }
    }

    private func buildHardwareSection() -> [NSMenuItem] {
        var items: [NSMenuItem] = []

        if Defaults[.showBatteryCycleCount] {
            items.append(
                createInfoItem(label: String(localized: "Cycle Count"), keyPath: \.cycleCountText)
            )
        }
        if Defaults[.showBatteryHealth] {
            items.append(
                createInfoItem(
                    label: String(localized: "Battery Health"),
                    keyPath: \.batteryHealthText
                )
            )
        }

        return items
    }

    private func buildEnergyImpactSection() -> [NSMenuItem] {
        var items: [NSMenuItem] = []

        if Defaults[.showSignificantEnergyApps] {
            items.append(
                createDynamicMenuItem(
                    view: SignificantEnergyMenuView(service: viewModel.significantEnergyService)
                )
            )
        }

        return items
    }

    private func createInfoItem(
        label: String,
        keyPath: KeyPath<MenuViewModel, String>
    ) -> NSMenuItem {
        createMenuItem(
            view: BatteryAdditionalInfoObserverView(
                label: label,
                viewModel: viewModel,
                keyPath: keyPath
            )
        )
    }

    private static let menuWidth: CGFloat = 300

    private func createMenuItem<V: View>(view: V) -> NSMenuItem {
        let hostingView = NSHostingView(rootView: view)
        let height = hostingView.fittingSize.height
        hostingView.frame = NSRect(
            x: 0,
            y: 0,
            width: Self.menuWidth,
            height: height
        )

        let menuItem = NSMenuItem()
        menuItem.view = hostingView

        return menuItem
    }

    private func createDynamicMenuItem<V: View>(view: V) -> NSMenuItem {
        let hostingView = DynamicallyResizingHostingView(rootView: view)
        let height = hostingView.fittingSize.height
        hostingView.frame = NSRect(
            x: 0,
            y: 0,
            width: Self.menuWidth,
            height: height
        )

        let menuItem = NSMenuItem()
        menuItem.view = hostingView
        hostingView.menuItem = menuItem

        return menuItem
    }

    static var shouldShowManageChargingToggle: Bool {
        true
    }

    static func setManageCharging(_ enabled: Bool) {
        Defaults[.manageCharging] = enabled
    }

    private func setManageCharging(_ enabled: Bool) {
        guard enabled else {
            Self.setManageCharging(false)
            return
        }

        do {
            try ChargingHelperManager.shared.install()
            let helperStatus = ChargingHelperManager.shared.helperStatus
            guard helperStatus == .installed || helperStatus == .requiresApproval else {
                return
            }

            Self.setManageCharging(true)
            Defaults[.launchAtLogin] = true
            LaunchAtLoginService.shared.setLaunchAtLogin(true)

            if helperStatus == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            let errorMessage = error.localizedDescription
            Task { @MainActor in
                let tip = String(localized: "Tip: Check System Settings -> General -> Login Items. Ensure Stasis is allowed to run in the background. If it is already on, try toggling it off and on again.")
                NSAlert.show(
                    title: String(localized: "Failed to enable charging helper"),
                    message: "\(errorMessage)\n\n\(tip)",
                    style: .warning
                )
            }
        }
    }

    @objc private func handleSettings() {
        settingsWindowController.showSettings()
    }

    @objc private func handleQuit() {
        viewModel.quit()
    }
}

@MainActor
struct ManageChargingToggleView: View {
    @Default(.manageCharging) private var manageCharging
    let onChange: @MainActor (Bool) -> Void

    var body: some View {
        HStack {
            Text("Manage charging")
            Spacer(minLength: 20)
            Toggle(
                "Manage charging",
                isOn: Binding(
                    get: { manageCharging },
                    set: { newValue in
                        onChange(newValue)
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
        }
        .foregroundColor(.secondary)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}

struct BatteryMainInfoView: View {
    let viewModel: MenuViewModel

    var body: some View {
        BatteryMainInfo(
            label: String(localized: "Battery"),
            value: viewModel.batteryPercentageText
        )
    }
}

struct BatteryAdditionalInfoObserverView: View {
    let label: String
    let viewModel: MenuViewModel
    let keyPath: KeyPath<MenuViewModel, String>

    var body: some View {
        BatteryAdditionalInfo(label: label, value: viewModel[keyPath: keyPath])
    }
}

struct PowerSankeyViewWrapper: View {
    let viewModel: MenuViewModel

    private var shouldShowOutput: Bool {
        switch Defaults[.outputVisualizationMode] {
        case .off:
            return false
        case .powerOnly:
            return viewModel.adapterConnected
        case .batteryOnly:
            return !viewModel.adapterConnected
        case .always:
            return true
        }
    }

    var body: some View {
        let reading = viewModel.menuPower
        if let source = reading.powerSource, let battery = reading.batteryWatts,
           let adapter = reading.adapterWatts, let load = reading.macWatts {
            PowerSankeyView(
                powerSource: source,
                isCharging: reading.isCharging == true,
                batteryPower: battery,
                adapterPower: adapter,
                systemPower: load,
                outputPower: shouldShowOutput ? (reading.outputWatts ?? 0) : 0,
                outputPortPowers: shouldShowOutput ? (reading.outputPorts ?? []).map(\.powerWatts) : [],
                outputIcons: shouldShowOutput ? viewModel.outputIcons : [],
                hasMultiPort: viewModel.hasMultiPort,
                connectedAccessories: viewModel.connectedAccessories,
                adapterConnected: reading.adapterConnected == true
            )
        } else {
            Label("Unavailable", systemImage: "bolt.slash")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 137)
        }
    }
}

struct ChargeLimitOverrideToggleView: View {
    let viewModel: MenuViewModel

    var body: some View {
        HStack {
            Text("Charge Limit Override")
            Spacer(minLength: 20)
            Toggle(
                "Charge Limit Override",
                isOn: Binding(
                    get: { viewModel.chargeLimitOverrideActive },
                    set: { _ in viewModel.toggleChargeLimitOverride() }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
        }
        .foregroundColor(.secondary)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}

struct ForceDischargeToggleView: View {
    let viewModel: MenuViewModel

    var body: some View {
        HStack {
            Text("Force Discharge")
            Spacer(minLength: 20)
            Toggle(
                "Force Discharge",
                isOn: Binding(
                    get: { viewModel.forceDischargeActive },
                    set: { _ in viewModel.toggleForceDischarge() }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
        }
        .foregroundColor(.secondary)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}

struct ChargeToLimitToggleView: View {
    let viewModel: MenuViewModel

    var body: some View {
        HStack {
            Text("Top-up to Limit")
            Spacer(minLength: 20)
            Toggle(
                "Top-up to Limit",
                isOn: Binding(
                    get: { viewModel.chargeToLimitActive },
                    set: { _ in viewModel.toggleChargeToLimit() }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
        }
        .foregroundColor(.secondary)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}

struct BatteryCalibrationToggleView: View {
    let viewModel: MenuViewModel

    var body: some View {
        HStack {
            Text("Battery Calibration")
            Spacer(minLength: 20)
            Toggle(
                "Battery Calibration",
                isOn: Binding(
                    get: { viewModel.isCalibrating },
                    set: { _ in viewModel.toggleCalibration() }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
        }
        .foregroundColor(.secondary)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}
