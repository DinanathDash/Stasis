import Defaults
import SwiftUI

struct DashboardSettingsView: View {
    var scrollRequest: SettingsScrollRequest? = nil
    @Default(.showPowerSource) var showPowerSource
    @Default(.showTimeTillDischarge) var showTimeTillDischarge
    @Default(.showUptime) var showUptime
    @Default(.showBatteryMode) var showBatteryMode
    @Default(.showBatteryTemperature) var showBatteryTemperature
    @Default(.showBatteryCycleCount) var showBatteryCycleCount
    @Default(.showBatteryHealth) var showBatteryHealth
    @Default(.showInternalPower) var showInternalPower
    @Default(.showExternalPower) var showExternalPower
    @Default(.showSessionEnergy) var showSessionEnergy
    @Default(.showPowerDistribution) var showPowerDistribution
    @Default(.showTwoDecimalPowerValues) var showTwoDecimalPowerValues
    @Default(.showOutputPortsText) var showOutputPortsText
    @Default(.outputVisualizationMode) var outputVisualizationMode
    @Default(.showSignificantEnergyApps) var showSignificantEnergyApps

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section {
                    Button {
                        AppDelegate.shared?.showDashboardWindow()
                    } label: {
                        Label("Open Dashboard", systemImage: "gauge.with.dots.needle.bottom.50percent")
                    }
                }

                Section {
                    Toggle("Power source", isOn: $showPowerSource)
                    Toggle("Time until discharge", isOn: $showTimeTillDischarge)
                    Toggle("Uptime", isOn: $showUptime)
                    Toggle("Battery mode", isOn: $showBatteryMode)
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Status")
                        Text(
                            "General system and battery status information shown in the menu dropdown."
                        )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                }
                .id(SettingsSectionID.dashboardStatus)

                Section("Battery Health") {
                    Toggle("Cycle count", isOn: $showBatteryCycleCount)
                    Toggle("Health", isOn: $showBatteryHealth)
                    Toggle("Temperature", isOn: $showBatteryTemperature)
                }
                .id(SettingsSectionID.dashboardBatteryHealth)

                Section("Power") {
                    Toggle("Battery Power Metrics", isOn: $showInternalPower)
                    Toggle("Adapter Power Metrics", isOn: $showExternalPower)
                    Toggle("Session Energy", isOn: $showSessionEnergy)
                }
                .id(SettingsSectionID.dashboardPower)

                Section("Energy Impact") {
                    Toggle("Apps using significant energy", isOn: $showSignificantEnergyApps)
                }
                .id(SettingsSectionID.dashboardEnergyImpact)

                Section("Visuals") {
                    Toggle("Power distribution diagram", isOn: $showPowerDistribution)
                    Toggle(
                        "Two decimal places for power values",
                        isOn: $showTwoDecimalPowerValues
                    )
                    .disabled(!showPowerDistribution)
                    Picker("Show outgoing output", selection: $outputVisualizationMode) {
                        Text("Off").tag(OutputVisualizationMode.off)
                        Text("Power Only").tag(OutputVisualizationMode.powerOnly)
                        Text("Battery Only").tag(OutputVisualizationMode.batteryOnly)
                        Text("Always").tag(OutputVisualizationMode.always)
                    }
                    .disabled(!showPowerDistribution)
                    Toggle("Output ports text row", isOn: $showOutputPortsText)
                        .disabled(!showPowerDistribution || outputVisualizationMode == .off)
                }
                .id(SettingsSectionID.dashboardVisuals)
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .scrollEdgeEffectStyleSoftIfAvailable()
            .settingsScrollSync(scrollRequest, using: proxy)
        }
    }
}

#Preview {
    DashboardSettingsView()
}
