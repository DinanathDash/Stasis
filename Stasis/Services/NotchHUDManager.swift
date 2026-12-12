import AppKit
import Defaults
import Foundation
import Observation
import SwiftUI

@MainActor
class NotchHUDManager {
    private var windows: [NotchWindow] = []
    private let viewModel: MenuViewModel
    private nonisolated(unsafe) var powerStateObservationTask: Task<Void, Never>?
    private nonisolated(unsafe) var viewModelObservationTask: Task<Void, Never>?
    private nonisolated(unsafe) var defaultsObservationTask: Task<Void, Never>?
    private nonisolated(unsafe) var showAnimationTask: Task<Void, Never>?
    private nonisolated(unsafe) var hideTask: Task<Void, Never>?
    private let state = NotchHUDState() // Persistent state for smooth animations

    // Track previous states to detect changes
    private var previousChargingMode: ChargingMode?
    private var previousLowPowerMode: Bool?
    private var previousForceDischarge: Bool?
    private var previousAdapterConnected: Bool?
    private var previousCalibrationStatus: CalibrationStatus?
    private var previousChargeLimitOverride: Bool?
    private var previousChargeToLimit: Bool?
    private var previousManageCharging: Bool?

    init(viewModel: MenuViewModel) {
        self.viewModel = viewModel
        startObserving()
    }

    func stop() {
        powerStateObservationTask?.cancel()
        powerStateObservationTask = nil
        viewModelObservationTask?.cancel()
        viewModelObservationTask = nil
        defaultsObservationTask?.cancel()
        defaultsObservationTask = nil
        showAnimationTask?.cancel()
        showAnimationTask = nil
        hideTask?.cancel()
        hideTask = nil
        for window in windows {
            window.orderOut(nil)
        }
    }

    deinit {
        powerStateObservationTask?.cancel()
        viewModelObservationTask?.cancel()
        defaultsObservationTask?.cancel()
        showAnimationTask?.cancel()
        hideTask?.cancel()
    }

    private func startObserving() {
        powerStateObservationTask = Task { [weak self] in
            // Wait for initial values to settle
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }

            // Set initial state without triggering HUD
            self.previousChargingMode = self.viewModel.chargingMode
            self.previousLowPowerMode = self.viewModel.isLowPowerModeEnabled
            self.previousForceDischarge = self.viewModel.forceDischargeActive
            self.previousAdapterConnected = self.viewModel.adapterConnected
            self.previousCalibrationStatus = Defaults[.calibrationStatus]
            self.previousChargeLimitOverride = self.viewModel.chargeLimitOverrideActive
            self.previousChargeToLimit = self.viewModel.chargeToLimitActive
            self.previousManageCharging = Defaults[.manageCharging]

            for await _ in NotificationCenter.default.notifications(named: .NSProcessInfoPowerStateDidChange) {
                guard !Task.isCancelled else { break }
                self.checkStateAndShowHUD()
            }
        }

        viewModelObservationTask = Task { [weak self] in
            // Give time for initial properties to settle
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
            while !Task.isCancelled {
                guard let self else { return }
                let gate = HUDContinuationGate()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        gate.store(continuation)
                        withObservationTracking {
                            _ = self.viewModel.chargingMode
                            _ = self.viewModel.isLowPowerModeEnabled
                            _ = self.viewModel.forceDischargeActive
                            _ = self.viewModel.adapterConnected
                            _ = self.viewModel.chargeLimitOverrideActive
                            _ = self.viewModel.chargeToLimitActive
                        } onChange: {
                            Task { @MainActor in
                                gate.resume()
                            }
                        }
                    }
                } onCancel: {
                    gate.resume()
                }
                guard !Task.isCancelled else { break }
                self.checkStateAndShowHUD()
            }
        }

        defaultsObservationTask = Task { [weak self] in
            // Observe defaults for calibration
            for await _ in Defaults.updates(
                [.calibrationStatus, .manageCharging],
                initial: false
            ) {
                guard let self, !Task.isCancelled else { break }
                self.checkStateAndShowHUD()
            }
        }
    }

    private nonisolated final class HUDContinuationGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var alreadyResumed = false

        func store(_ continuation: CheckedContinuation<Void, Never>) {
            lock.lock()
            if alreadyResumed {
                lock.unlock()
                continuation.resume()
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func resume() {
            lock.lock()
            guard !alreadyResumed else {
                lock.unlock()
                return
            }
            alreadyResumed = true
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume()
        }
    }

    private func checkStateAndShowHUD() {
        guard Defaults[.enableNotchHUD] else { return }

        if !Defaults[.showNotchHUDOnLockScreen] {
            if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
               let isLocked = session["CGSSessionScreenIsLocked"] as? Bool,
               isLocked
            {
                return
            }
        }

        let currentChargingMode = viewModel.chargingMode
        let currentLowPowerMode = viewModel.isLowPowerModeEnabled
        let currentForceDischarge = viewModel.forceDischargeActive
        let currentAdapterConnected = viewModel.adapterConnected
        let currentCalibrationStatus = Defaults[.calibrationStatus]
        let currentChargeLimitOverride = viewModel.chargeLimitOverrideActive
        let currentChargeToLimit = viewModel.chargeToLimitActive
        let currentManageCharging = Defaults[.manageCharging]

        // Determine what changed
        let modeChanged = currentChargingMode != previousChargingMode
        let lpmChanged = currentLowPowerMode != previousLowPowerMode
        let fdChanged = currentForceDischarge != previousForceDischarge
        let adapterChanged = currentAdapterConnected != previousAdapterConnected
        let calChanged = currentCalibrationStatus != previousCalibrationStatus
        let overrideChanged = currentChargeLimitOverride != previousChargeLimitOverride
        let topupChanged = currentChargeToLimit != previousChargeToLimit
        let manageChargingChanged = currentManageCharging != previousManageCharging

        // If something relevant changed, show HUD
        if modeChanged || lpmChanged || fdChanged || adapterChanged || calChanged || overrideChanged || topupChanged || manageChargingChanged {
            let text = determineStatusText(
                chargingMode: currentChargingMode,
                lowPowerMode: currentLowPowerMode,
                forceDischarge: currentForceDischarge,
                adapterConnected: currentAdapterConnected,
                lpmChanged: lpmChanged,
                calibrationStatus: currentCalibrationStatus,
                chargeLimitOverride: currentChargeLimitOverride,
                overrideChanged: overrideChanged,
                chargeToLimit: currentChargeToLimit,
                topupChanged: topupChanged,
                manageCharging: currentManageCharging,
                manageChargingChanged: manageChargingChanged
            )
            showHUD(with: text)
        }

        // Update tracking
        previousChargingMode = currentChargingMode
        previousLowPowerMode = currentLowPowerMode
        previousForceDischarge = currentForceDischarge
        previousAdapterConnected = currentAdapterConnected
        previousCalibrationStatus = currentCalibrationStatus
        previousChargeLimitOverride = currentChargeLimitOverride
        previousChargeToLimit = currentChargeToLimit
        previousManageCharging = currentManageCharging
    }

    private func determineStatusText(
        chargingMode: ChargingMode,
        lowPowerMode: Bool,
        forceDischarge: Bool,
        adapterConnected: Bool,
        lpmChanged: Bool,
        calibrationStatus: CalibrationStatus,
        chargeLimitOverride: Bool,
        overrideChanged: Bool,
        chargeToLimit: Bool,
        topupChanged: Bool,
        manageCharging: Bool,
        manageChargingChanged: Bool
    ) -> String {
        if manageChargingChanged {
            return Self.manageChargingStatusText(isEnabled: manageCharging)
        }

        if calibrationStatus != .idle {
            if !adapterConnected && calibrationStatus != .discharging {
                return String(localized: "Calibrating (Paused - Plug in)")
            }
            if calibrationStatus == .discharging {
                return String(localized: "Calibrating (Discharging)")
            }
            if calibrationStatus == .charging {
                return String(localized: "Calibrating (Charging up)")
            }
            if calibrationStatus == .resting {
                return String(localized: "Calibrating (Resting)")
            }
        }

        if overrideChanged && chargeLimitOverride {
            return String(localized: "Charging to \(100.formattedPercentage) (Override)")
        }

        if topupChanged && chargeToLimit {
            return String(localized: "Top-up to Limit")
        }
        if lowPowerMode && lpmChanged {
            return String(localized: "Low Power Mode")
        }
        if forceDischarge {
            return String(localized: "Force Discharging")
        }
        if !adapterConnected {
            return String(localized: "On Battery")
        }
        if chargingMode == .discharging {
            // If adapter is connected but we are discharging (and not force discharging), we must be draining to limit
            return String(localized: "Draining to Limit")
        }
        if chargingMode == .charging {
            return String(localized: "Charging")
        }
        if chargingMode == .pluggedIn {
            if Defaults[.manageCharging] {
                // If manage charging is on and we are plugged in but not charging
                let level = viewModel.displayPercentage
                if level >= Defaults[.chargeLimit] {
                    return String(localized: "Limit Reached")
                } else if Defaults[.sailingMode] {
                    return String(localized: "Sailing Mode")
                } else {
                    return String(localized: "On Hold")
                }
            }
            if viewModel.displayPercentage == 100 {
                return String(localized: "Fully Charged")
            }
            return String(localized: "Plugged In")
        }
        return String(localized: "Unknown")
    }

    static func manageChargingStatusText(isEnabled: Bool) -> String {
        String(localized: isEnabled ? "Managed Charging Enabled" : "Charge Limit Disabled")
    }

    private func showHUD(with text: String) {
        let displayMode = Defaults[.notchHUDDisplayMode]
        var targetScreens: [NSScreen] = []

        if displayMode == .macDisplayOnly {
            // Find the screen with a physical notch
            if let notchScreen = NSScreen.screens.first(where: { NotchWindow.hasNotch(screen: $0) }) {
                targetScreens.append(notchScreen)
            } else if let mainScreen = NSScreen.main {
                // Fallback to main if no notch is found, maybe it's an older Mac display
                targetScreens.append(mainScreen)
            }
        } else {
            // Show on all screens
            targetScreens = NSScreen.screens
        }

        let wasVisible = !windows.isEmpty && windows.first?.isVisible == true

        // Ensure state starts collapsed if window is not visible
        if !wasVisible {
            state.isVisible = false
            let soundSelection = Defaults[.notchHUDSound]
            if soundSelection != .none {
                NSSound(named: NSSound.Name(soundSelection.rawValue))?.play()
            }
        }

        // Update state content
        state.statusText = text
        state.batteryLevel = viewModel.displayPercentage
        state.chargingMode = viewModel.chargingMode
        state.isLowPowerModeEnabled = viewModel.isLowPowerModeEnabled

        // Match windows count to targetScreens
        while windows.count < targetScreens.count {
            let window = NotchWindow()
            window.contentHeight = 36
            window.shadowPadding = 0
            window.hasShadow = false
            windows.append(window)
        }
        while windows.count > targetScreens.count {
            let window = windows.removeLast()
            window.orderOut(nil)
        }

        // Ensure the windows are shown with the view bound to our state
        for (index, targetScreen) in targetScreens.enumerated() {
            let window = windows[index]

            if window.contentView == nil || !wasVisible {
                var calculatedNotchWidth: CGFloat = 180.0
                if #available(macOS 12.0, *) {
                    if let leftArea = targetScreen.auxiliaryTopLeftArea,
                       let rightArea = targetScreen.auxiliaryTopRightArea,
                       leftArea.width > 0, rightArea.width > 0
                    {
                        let gap = rightArea.minX - leftArea.maxX
                        if gap > 0 {
                            calculatedNotchWidth = gap
                        }
                    } else {
                        // Responsive fallback
                        let scale = targetScreen.frame.width / 1470.0
                        calculatedNotchWidth = 180.0 * max(0.8, min(scale, 1.5))
                    }
                } else {
                    let scale = targetScreen.frame.width / 1470.0
                    calculatedNotchWidth = 180.0 * max(0.8, min(scale, 1.5))
                }

                let contentView = ChargingNotchView(state: state, notchWidth: calculatedNotchWidth)
                let safeAreaTop = targetScreen.safeAreaInsets.top
                let menuBarHeight = targetScreen.frame.maxY - targetScreen.visibleFrame.maxY

                let notchHeight: CGFloat
                if safeAreaTop > 0 {
                    notchHeight = safeAreaTop
                } else if menuBarHeight > 0 {
                    notchHeight = menuBarHeight
                } else {
                    notchHeight = 32 // Fallback if menu bar is hidden
                }

                window.contentHeight = notchHeight
                window.showNotch(on: targetScreen, content: contentView)
            }
        }

        showAnimationTask?.cancel()
        if !wasVisible {
            // Trigger animation on next runloop tick so view is in hierarchy
            showAnimationTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(50))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                self.state.isVisible = true
            }
        } else {
            state.isVisible = true
        }

        // Cancel existing hide task
        hideTask?.cancel()

        // Create new hide task
        hideTask = Task { [weak self] in
            let duration = Defaults[.notchHUDDisplayDuration]
            do {
                try await Task.sleep(for: .seconds(duration))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }

            self.showAnimationTask?.cancel()
            self.showAnimationTask = nil
            // Trigger SwiftUI collapse animation
            self.state.isVisible = false

            // Wait for spring animation to finish then close windows
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            for window in self.windows {
                window.orderOut(nil)
            }
        }
    }
}
