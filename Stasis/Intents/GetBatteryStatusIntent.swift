import AppIntents
import Defaults
import Foundation

struct GetBatteryStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Battery Status"
    static let description = IntentDescription("Get current battery percentage, charge limit, charging mode, wattage, health, and temperature from Stasis.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let appDelegate = AppDelegate.shared,
              let (batteryService, _, viewModel, _) = await appDelegate.ensureServicesReady()
        else {
            throw CustomIntentError.stasisNotReady
        }

        if !batteryService.metrics.hasPowerSourceData {
            await Self.waitForInitialMetrics(on: batteryService)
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
            modeText = "Charging"
        case .discharging:
            modeText = "On Battery (Discharging)"
        case .pluggedIn:
            if isSailing {
                modeText = "Sailing Mode (Limit: \(limit.formattedPercentage))"
            } else {
                modeText = "On Hold (Limit: \(limit.formattedPercentage))"
            }
        }

        let batteryWatts = abs(viewModel.batteryPower)
        let adapterWatts = abs(viewModel.adapterPower)
        let systemWatts = abs(viewModel.systemPower)

        let powerFlowDescription: String
        if viewModel.batteryPower > 0.5 {
            powerFlowDescription = String(format: "Charging battery at +%.1fW (AC Input: %.1fW)", batteryWatts, adapterWatts)
        } else if viewModel.batteryPower < -0.5 {
            powerFlowDescription = String(format: "Draining battery at -%.1fW (System load: %.1fW)", batteryWatts, systemWatts)
        } else if viewModel.adapterConnected {
            powerFlowDescription = String(format: "0.0W to battery — running on AC power (Input: %.1fW, System load: %.1fW)", adapterWatts, systemWatts)
        } else {
            powerFlowDescription = "0.0W battery flow"
        }

        let statusString = "Battery is at \(percentage.formattedPercentage) (\(modeText)). Power Flow: \(powerFlowDescription). Health: \(healthText), Temperature: \(tempText)."

        return .result(value: statusString, dialog: "\(statusString)")
    }

    @MainActor
    static func waitForInitialMetrics(on batteryService: BatteryService) async {
        guard !batteryService.metrics.hasPowerSourceData else { return }

        let gate = MetricsWaitGate()
        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(1))
            gate.resume()
        }
        defer { timeoutTask.cancel() }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                gate.attach(continuation)
                observeUntilReady(on: batteryService, gate: gate)
            }
        } onCancel: {
            gate.resume()
        }
    }

    @MainActor
    private static func observeUntilReady(on batteryService: BatteryService, gate: MetricsWaitGate) {
        guard !batteryService.metrics.hasPowerSourceData, !Task.isCancelled else {
            gate.resume()
            return
        }
        withObservationTracking {
            _ = batteryService.metrics.hasPowerSourceData
        } onChange: {
            Task { @MainActor in
                observeUntilReady(on: batteryService, gate: gate)
            }
        }
    }

    private nonisolated final class MetricsWaitGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var resumed = false

        func attach(_ continuation: CheckedContinuation<Void, Never>) {
            lock.lock()
            if resumed {
                lock.unlock()
                continuation.resume()
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func resume() {
            lock.lock()
            guard !resumed else {
                lock.unlock()
                return
            }
            resumed = true
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume()
        }
    }
}

enum CustomIntentError: Swift.Error, CustomLocalizedStringResourceConvertible {
    case stasisNotReady
    case calibrationUnavailable
    case invalidLimit(Int)
    case unsupportedOnOS(LocalizedStringResource)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .stasisNotReady:
            return "Stasis services are not ready or running."
        case .calibrationUnavailable:
            return "Battery calibration is not supported on this device."
        case let .invalidLimit(value):
            return "Charge limit \(value.formattedPercentage) is invalid. Must be between 50 and 100."
        case let .unsupportedOnOS(feature):
            return "\(feature) is not supported on this macOS version."
        }
    }
}
