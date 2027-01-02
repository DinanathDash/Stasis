import Defaults
import SwiftUI

enum DashboardLayout {
    static let minimumSize = CGSize(width: 750, height: 540)
    static let sidebarWidth: CGFloat = 268
    // Keep the Mac, battery and two ports in place when a reading drops out.
    static let flowHeight = DashboardPowerFlow.diagramHeight(rows: 4, minimum: 164) + 8
}

struct DashboardView: View {
    let viewModel: MenuViewModel
    var isVisible = true
    private let dashboard = DashboardTelemetry.shared
    @Default(.manageCharging) private var managed
    @Default(.chargeLimit) private var target
    @Default(.calibrationStatus) private var calibration

    static func chargeTarget(limit: Int, override: Bool, calibration: CalibrationStatus) -> Int {
        switch calibration {
        case .discharging: 15
        case .charging, .resting: 100
        case .idle: override ? 100 : limit
        }
    }

    var body: some View {
        DashboardContent(
            reading: dashboard.telemetry, history: dashboard.history,
            managed: managed,
            showSettings: { AppDelegate.shared?.showSettingsWindow() },
            override: overrideDescription,
            error: managed && viewModel.daemonSyncError ? String(localized: "Daemon Error - Settings Not Synced") : nil,
            target: Self.chargeTarget(limit: target, override: viewModel.chargeLimitOverrideActive, calibration: calibration)
        )
        .task(id: isVisible) {
            guard isVisible else { return }
            if let service = AppDelegate.shared?.currentBatteryService {
                await dashboard.observe(service)
            }
        }
    }

    private var overrideDescription: String? {
        guard managed, !viewModel.daemonSyncError else { return nil }
        if viewModel.isCalibrating { return String(localized: "Battery Calibration") }
        if viewModel.forceDischargeActive { return String(localized: "Force Discharge") }
        if viewModel.chargeLimitOverrideActive { return String(localized: "Charge Limit Override") }
        if viewModel.chargeToLimitActive { return String(localized: "Top-up to Limit") }
        return nil
    }
}

struct DashboardContent: View {
    let reading: PowerTelemetry
    let history: PowerHistory
    let managed: Bool
    let showSettings: () -> Void
    var override: String?
    var error: String?
    var target: Int?

    @Default(.showTwoDecimalPowerValues) private var precisePower
    @Default(.useHardwarePercentage) private var useHardwarePercentage
    @Default(.useRawHardwareHealth) private var useRawHardwareHealth
    @State private var showDetails = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    private var percentage: Int? {
        useHardwarePercentage ? reading.hardwarePercent ?? reading.chargePercent : reading.chargePercent
    }

    private var health: Int? {
        useRawHardwareHealth ? reading.estimatedHealthPercent ?? reading.reportedHealthPercent : reading.healthPercent
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    status
                    Divider()
                    batteryHealth
                    Divider()
                    recentActivity
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
            .scrollEdgeEffectStyleSoftIfAvailable()
            // A split column width alone is a preference. AppKit can otherwise restore a narrower divider.
            .frame(width: DashboardLayout.sidebarWidth)
            .navigationSplitViewColumnWidth(DashboardLayout.sidebarWidth)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            GeometryReader { geometry in
                let compact = geometry.size.height < 570
                ScrollView {
                    VStack(spacing: compact ? 12 : 18) {
                        power(showSummary: geometry.size.width >= 580, compact: compact)
                            .dashboardPanel(compact: compact)
                        DashboardHistoryView(
                            samples: history.samples, useRawHealth: useRawHardwareHealth,
                            chartHeight: min(320, max(compact ? 120 : 130, geometry.size.height - 466))
                        )
                        .dashboardPanel(compact: compact)
                    }
                    .frame(maxWidth: 960)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity)
                }
                .scrollEdgeEffectStyleSoftIfAvailable()
            }
            .frame(minWidth: 440)
            .navigationTitle("Dashboard")
            .toolbar {
                ToolbarItem(id: "dashboard.sidebar", placement: .navigation) {
                    Button {
                        columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
                    } label: {
                        Label("Toggle Sidebar", systemImage: "sidebar.left")
                    }
                    .keyboardShortcut("s", modifiers: [.control, .command])
                    .accessibilityIdentifier("dashboard.sidebar")
                    .help("Toggle Sidebar")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(action: showSettings) {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .help("Open Settings")
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .navigationTitle("Dashboard")
        // AppKit adds the toolbar to the SwiftUI content minimum, as it does in Settings.
        .frame(minWidth: DashboardLayout.minimumSize.width, minHeight: 450)
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text(percentage?.formattedPercentage ?? "—")
                    .font(.system(size: 46, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .fixedSize()
                    .accessibilityLabel(useHardwarePercentage && reading.hardwarePercent != nil
                        ? Text("Hardware Percentage") : Text("Battery percentage"))
                    .accessibilityValue(percentage?.formattedPercentage ?? String(localized: "Unavailable"))
                Spacer(minLength: 0)
                if let percentage {
                    Image(systemName: batterySymbol(percentage))
                        .font(.system(size: 26, weight: .regular))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            Text(reading.dashboardStatus)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            if let source = reading.dashboardSource {
                DashboardReadingRow(label: "Power Source", value: source)
            }
            if let minutes = reading.dashboardMinutes(target: managed ? target : nil) {
                DashboardReadingRow(
                    label: "Time Remaining",
                    value: Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
                )
            }
            if managed {
                DashboardReadingRow(label: "Stasis target", value: target?.formattedPercentage ?? String(localized: "Unavailable"))
            }
            if let message = error ?? override {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func batterySymbol(_ percentage: Int) -> String {
        if PowerHistory.Activity(reading) == .charging { return "battery.100.bolt" }
        switch percentage {
        case 88...: return "battery.100"
        case 63...: return "battery.75"
        case 38...: return "battery.50"
        case 13...: return "battery.25"
        default: return "battery.0"
        }
    }

    private var batteryHealth: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Battery Health")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            DashboardReadingRow(label: "Health", value: health?.formattedPercentage ?? "—")
            DashboardReadingRow(label: "Cycle Count", value: reading.cycleCount?.formatted() ?? "—")
            DashboardReadingRow(label: "Temperature", value: reading.temperatureCelsius.map(DashboardFormat.temperature) ?? "—")
            if let capacity = reading.fullCapacityMAh {
                DashboardReadingRow(label: "Full Charge Capacity", value: DashboardFormat.capacity(capacity))
            }
        }
    }

    private var recentActivity: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recent Activity")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            let intervals = history.activities
            if intervals.isEmpty {
                Text("No readings in this range")
                    .foregroundStyle(.secondary)
            }
            ForEach(intervals.suffix(5).reversed()) { interval in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: interval.icon)
                        .frame(width: 14)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 7) {
                            Text(interval.title).fixedSize()
                            Spacer(minLength: 0)
                            activityValues(interval)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(interval.title)
                                .fixedSize(horizontal: false, vertical: true)
                            activityValues(interval)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .font(.callout)
                .monospacedDigit()
                .accessibilityElement(children: .combine)
                .help(interval.start.formatted(date: .abbreviated, time: .standard))
            }
        }
    }

    private func activityValues(_ interval: PowerHistory.Interval) -> some View {
        HStack(spacing: 7) {
            if let percentage = interval.chargePercent {
                Text(percentage.formattedPercentage)
            }
            Text(interval.start, style: .time)
                .foregroundStyle(.secondary)
        }
        .fixedSize()
    }

    private func power(showSummary: Bool, compact: Bool) -> some View {
        VStack(spacing: compact ? 12 : 16) {
            HStack {
                Label("Power Flow", systemImage: "bolt")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if showSummary, reading.flow != nil {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) {
                            powerValue("Adapter", symbol: "powerplug", watts: reading.adapterWatts)
                            powerValue("Mac", symbol: "laptopcomputer", watts: reading.macWatts)
                            powerValue("Battery", symbol: "battery.100", watts: reading.batteryWatts, signed: true)
                        }
                        .fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                    Spacer(minLength: 8)
                }
                Button("Details") { showDetails = true }
                    .controlSize(.small)
                    .popover(isPresented: $showDetails) {
                        DashboardReadings(reading: reading)
                    }
            }
            VStack(spacing: compact ? 12 : 16) {
                if let flow = reading.flow {
                    DashboardPowerFlowView(
                        flow: flow, precise: precisePower,
                        portNumbers: reading.outputPorts?.map(\.portIndex) ?? []
                    )
                } else {
                    Label("Unavailable", systemImage: "bolt.slash")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 50)
                    if let watts = reading.batteryWatts {
                        DashboardReadingRow(
                            label: "Battery Power",
                            value: DashboardFormat.flowWatts(watts, precise: precisePower, signed: true)
                        )
                    } else if let capacity = reading.currentCapacityMAh {
                        DashboardReadingRow(label: "Current Capacity", value: DashboardFormat.capacity(capacity))
                    }
                    if let watts = reading.adapterWatts, watts > 0, reading.adapterConnected == true {
                        DashboardReadingRow(label: "Adapter Power", value: DashboardFormat.flowWatts(watts, precise: precisePower))
                    } else if let rating = reading.adapterRatedWatts {
                        DashboardReadingRow(label: "Rated Power", value: DashboardFormat.watts(Double(rating)))
                    }
                    if let watts = reading.outputWatts {
                        DashboardReadingRow(label: "Output Ports", value: DashboardFormat.flowWatts(watts, precise: precisePower))
                    }
                }
            }
            .frame(minHeight: DashboardLayout.flowHeight)
        }
    }

    private func powerValue(_ label: LocalizedStringKey, symbol: String, watts: Double?, signed: Bool = false) -> some View {
        let value = watts.map { DashboardFormat.flowWatts($0, precise: precisePower, signed: signed) }
        return HStack(spacing: 5) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
            Text(value ?? "—")
                .monospacedDigit()
        }
        .font(.callout)
        .help(label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value ?? String(localized: "Unavailable"))
    }

}

private extension View {
    @ViewBuilder
    func dashboardPanel(compact: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let content = frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, compact ? 12 : 18)
        if #available(macOS 26.0, *) {
            content
                .background(.primary.opacity(0.035), in: shape)
                .background { Color.clear.glassEffect(.regular, in: shape) }
                .overlay(shape.strokeBorder(.primary.opacity(0.065), lineWidth: 0.5))
        } else {
            content.background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.09), lineWidth: 1))
        }
    }
}

extension PowerTelemetry {
    func dashboardMinutes(target: Int?) -> Int? {
        guard let chargePercent, let minutesRemaining else { return nil }
        switch PowerHistory.Activity(self) {
        case .charging where isCharging == true && adapterConnected == true && chargePercent < 100:
            // macOS reports time to full, which cannot be treated as time to a lower ceiling.
            guard target == nil || target == 100 else { return nil }
            return minutesRemaining
        case .discharging where adapterConnected == false && isCharging == false:
            return minutesRemaining
        default:
            return nil
        }
    }

    var dashboardStatus: LocalizedStringKey {
        if powerSource == .both { return "Battery assisting" }
        switch PowerHistory.Activity(self) {
        case .charging: return "Charging"
        case .discharging: return "Discharging"
        case .idle: return "Battery idle"
        case .unavailable:
            if adapterConnected == true, isCharging == false { return "Plugged In (Not Charging)" }
            return "Unavailable"
        }
    }

    var dashboardSource: String? {
        switch powerSource {
        case .both: return String(localized: "Battery & Power Adapter")
        case .battery: return String(localized: "Battery")
        case .acAdapter: return String(localized: "Power Adapter")
        case nil:
            if adapterConnected == false { return String(localized: "Battery") }
            if adapterConnected == true, PowerHistory.Activity(self) == .charging {
                return String(localized: "Power Adapter")
            }
            return nil
        }
    }
}

private extension PowerHistory.Interval {
    var title: LocalizedStringKey {
        if powerSource == .both { return "Battery assisting" }
        return switch activity {
        case .charging: "Charging"
        case .discharging: "Discharging"
        case .idle: "Battery idle"
        case .unavailable: "Unavailable"
        }
    }

    var icon: String {
        if powerSource == .both { return "bolt.badge.clock" }
        return switch activity {
        case .charging: "bolt.fill"
        case .discharging: "arrow.down"
        case .idle: "pause"
        case .unavailable: "questionmark.circle"
        }
    }
}

enum DashboardFormat {
    static func flowWatts(_ value: Double, precise: Bool, signed: Bool = false) -> String {
        let digits = precise || (value != 0 && abs(value) < 0.1) ? 2 : 1
        let number = value.formatted(
            .number.precision(.fractionLength(digits))
            .sign(strategy: signed ? .always(includingZero: false) : .automatic)
        )
        return String(localized: "\(number) W")
    }

    static func temperature(_ value: Double) -> String {
        Measurement(value: value, unit: UnitTemperature.celsius)
            .formatted(.measurement(width: .narrow, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(1))))
    }

    static func capacity(_ value: Int) -> String {
        String(localized: "\(value.formatted()) mAh")
    }

    static func signedWatts(_ value: Double) -> String {
        let number = value.formatted(.number.precision(.fractionLength(0...2)).sign(strategy: .always(includingZero: false)))
        return String(localized: "\(number) W")
    }

    static func watts(_ value: Double) -> String {
        let number = value.formatted(.number.precision(.fractionLength(0...2)))
        return String(localized: "\(number) W")
    }
}

private struct DashboardReadings: View {
    let reading: PowerTelemetry

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if reading.adapterConnected == true {
                    adapter
                    Divider()
                }
                system
                Divider()
                battery
            }
            .padding(20)
        }
        .frame(width: 375, height: 415)
    }

    private var adapter: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Power Adapter", systemImage: "powerplug")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            row("Rated Power", reading.adapterRatedWatts.map { DashboardFormat.watts(Double($0)) })
            row("Power", reading.adapterWatts.map(DashboardFormat.watts))
            row("Voltage", voltage(reading.adapterVolts))
            row("Current", current(reading.adapterAmps))
        }
    }

    private var system: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Mac Power", systemImage: "laptopcomputer")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            row("Power", reading.macWatts.map(DashboardFormat.watts))
            row("Output Ports", reading.outputWatts.map(DashboardFormat.watts))
            ForEach(reading.outputPorts ?? []) { port in
                row("Port \(port.portIndex)", DashboardFormat.watts(port.powerWatts))
            }
            if reading.macWatts != nil {
                let explanation: LocalizedStringKey = reading.outputWatts == nil
                    ? "Mac power includes conversion losses and any unreported port loads."
                    : "Mac power includes conversion losses."
                Text(explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var battery: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Battery", systemImage: "battery.100")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            row("macOS Percentage", reading.chargePercent?.formattedPercentage)
            row("Hardware Percentage", reading.hardwarePercent?.formattedPercentage)
            row("Power", reading.batteryWatts.map(DashboardFormat.signedWatts))
            row("Voltage", voltage(reading.batteryVolts))
            row("Current", current(reading.batteryAmps))
            Text("Battery power is positive while charging and negative while discharging.")
                .font(.caption)
                .foregroundStyle(.secondary)
            row("Current Capacity", capacity(reading.currentCapacityMAh))
            row("Full Charge Capacity", capacity(reading.fullCapacityMAh))
            row("Battery Health", health)
            row("Cycle Count", reading.cycleCount?.formatted())
        }
    }

    private var health: String? {
        var sources = [String]()
        if let reported = reading.reportedHealthPercent {
            sources.append(String(localized: "\(reported.formattedPercentage) (macOS)"))
        }
        if let estimated = reading.estimatedHealthPercent {
            sources.append(String(localized: "\(estimated.formattedPercentage) (Stasis)"))
        }
        return sources.isEmpty ? nil : sources.joined(separator: " · ")
    }

    private func voltage(_ value: Double?) -> String? {
        value.map { measurement($0, unit: UnitElectricPotentialDifference.volts) }
    }

    private func current(_ value: Double?) -> String? {
        value.map { measurement($0, unit: UnitElectricCurrent.amperes) }
    }

    private func measurement<Unit: Dimension>(_ value: Double, unit: Unit) -> String {
        Measurement(value: value, unit: unit)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0...3))))
    }

    private func capacity(_ value: Int?) -> String? {
        value.map(DashboardFormat.capacity)
    }

    private func row(_ label: LocalizedStringKey, _ value: String?, symbol: String? = nil) -> some View {
        DashboardReadingRow(label: label, value: value ?? String(localized: "Unavailable"), symbol: symbol)
            .textSelection(.enabled)
    }
}

private struct DashboardReadingRow: View {
    let label: LocalizedStringKey
    let value: String
    var symbol: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if let symbol {
                Image(systemName: symbol)
                    .frame(width: 16)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    Text(label).foregroundStyle(.secondary).fixedSize()
                    Spacer(minLength: 0)
                    Text(value).fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(label).foregroundStyle(.secondary)
                    Text(value)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            .monospacedDigit()
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}
