import AppIntents
import AppKit
import Defaults
import IOKit
import Observation

class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusBarManager: StatusBarManager!
    private var batteryService: BatteryService!
    private var viewModel: MenuViewModel!
    private var menuBuilder: MenuBuilder!
    private var chargeManager: ChargeManager!
    private var calibrationManager: CalibrationManager!
    private var significantEnergyService: SignificantEnergyService!
    private var notchHUDManager: NotchHUDManager!
    private var settingsWindowController: SettingsWindowController!
    private let dashboardWindowController = DashboardWindowController()
    private var menu: NSMenu!
    private let updaterManager = UpdaterManager.shared
    private var settingsObservation: Task<Void, Never>?
    private var adapterObservation: Task<Void, Never>?
    private var significantEnergyObservation: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var didWakeObserver: NSObjectProtocol?
    private var willSleepObserver: NSObjectProtocol?
    private var isMenuOpen = false
    private var needsMenuRebuild = false

    @MainActor
    private(set) static var shared: AppDelegate?

    override init() {
        super.init()
        Self.shared = self
    }

    var currentBatteryService: BatteryService? {
        batteryService
    }

    var currentChargeManager: ChargeManager? {
        chargeManager
    }

    var currentViewModel: MenuViewModel? {
        viewModel
    }

    var currentCalibrationManager: CalibrationManager? {
        calibrationManager
    }

    @MainActor
    func ensureServicesReady() async -> (BatteryService, ChargeManager, MenuViewModel, CalibrationManager)? {
        await startupTask?.value
        if let batteryService, let chargeManager, let viewModel, let calibrationManager {
            return (batteryService, chargeManager, viewModel, calibrationManager)
        }
        return nil
    }

    @objc func showDashboardWindow() {
        Task { @MainActor [weak self] in
            guard let self, let (service, _, model, _) = await ensureServicesReady() else { return }
            dashboardWindowController.showDashboard(viewModel: model, batteryService: service)
        }
    }

    @objc func showSettingsWindow() {
        settingsWindowController?.showSettings()
    }

    @objc func openMenuBarMenu() {
        statusBarManager?.openMenu()
    }

    func applicationDidFinishLaunching(_: Notification) {
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        StasisLogger.info("Stasis launched (version: \(appVersion))")

        // Perform first‑run / version‑upgrade reset of user defaults
        let launchState = resetStasisPreferencesIfNeeded()
        // Exit the app immediately if the device doesn't have a battery
        let batteryIOService = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("AppleSmartBattery")
        )
        guard batteryIOService != 0 else {
            Self.isRestarting = true
            NSApplication.shared.terminate(nil)
            return
        }
        IOObjectRelease(batteryIOService)

        StasisShortcutsProvider.updateAppShortcutParameters()

        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )

        startupTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            // Auto-update the Privileged Helper Daemon if already installed, or install on first run.
            if ChargingHelperManager.shared.isInstalled {
                if launchState == .updated {
                    do {
                        try ChargingHelperManager.shared.forceUpgrade()
                    } catch {
                        StasisLogger.error("forceUpgrade failed: \(error.localizedDescription)")
                    }
                }
            } else if launchState == .firstRun {
                try? ChargingHelperManager.shared.install()
            }
            guard !Task.isCancelled else { return }
            await self.setupServices()
            guard !Task.isCancelled else { return }
            self.setupMenu()
            self.updaterManager.start()
        }
    }

    func application(_: NSApplication, open urls: [URL]) {
        for url in urls {
            StasisURLHandler.shared.handleURL(url)
        }
    }

    @objc private func handleGetURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent _: NSAppleEventDescriptor) {
        guard let urlString = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: urlString)
        else {
            return
        }
        StasisURLHandler.shared.handleURL(url)
    }

    static var isRestarting = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.isRestarting {
            return .terminateNow
        }
        let alert = NSAlert()
        alert.icon = NSImage(named: "AppIcon")
        alert.messageText = String(localized: "Quit Stasis?")
        alert.informativeText = String(localized: "Quitting Stasis will stop the background helper services. Battery charging limits and protections will no longer work.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Don't Quit"))
        alert.addButton(withTitle: String(localized: "Quit Anyway"))

        alert.window.level = .screenSaver
        alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
        }

        NSSound.beep()
        let response = alert.runModal()
        guard response != .alertFirstButtonReturn else { return .terminateCancel }
        return finishRecordingHistory(sender)
    }

    private func finishRecordingHistory(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let batteryService else { return .terminateNow }
        batteryService.onPowerSample = nil
        Task { @MainActor in
            await DashboardTelemetry.shared.flush()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_: Notification) {
        startupTask?.cancel()
        startupTask = nil
        settingsObservation?.cancel()
        settingsObservation = nil
        adapterObservation?.cancel()
        adapterObservation = nil
        significantEnergyObservation?.cancel()
        significantEnergyObservation = nil
        if let didWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(didWakeObserver)
            self.didWakeObserver = nil
        }
        if let willSleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(willSleepObserver)
            self.willSleepObserver = nil
        }
        notchHUDManager?.stop()
        calibrationManager?.stop()
        chargeManager?.stop()
        significantEnergyService?.stopOpenMenuPolling()
        batteryService?.stop()
        ChargingHelperManager.shared.disconnect()
        StasisLogger.flush()
    }

    private func setupServices() async {
        let dashboard = DashboardTelemetry.shared
        async let restore: Void = dashboard.restoreHistory()
        batteryService = BatteryService()
        batteryService.onPowerSample = { battery, adapter, helperSampleTime, visible in
            dashboard.receive(
                battery: battery, adapter: adapter, helperSampleTime: helperSampleTime, dashboardVisible: visible
            )
        }
        await batteryService.loadCapabilities()
        await restore
        chargeManager = ChargeManager(batteryService: batteryService)
        calibrationManager = CalibrationManager(batteryService: batteryService, chargeManager: chargeManager)
        significantEnergyService = SignificantEnergyService()
        viewModel = MenuViewModel(
            batteryService: batteryService,
            chargeManager: chargeManager,
            significantEnergyService: significantEnergyService
        )
        settingsWindowController = SettingsWindowController(
            capabilities: batteryService.deviceCapabilities,
            chargeManager: chargeManager
        )
        menuBuilder = MenuBuilder(
            viewModel: viewModel,
            settingsWindowController: settingsWindowController
        )
        statusBarManager = StatusBarManager(viewModel: viewModel)
        notchHUDManager = NotchHUDManager(viewModel: viewModel)
    }

    private func setupMenu() {
        // Ensure the helper manager status is refreshed after potential reset
        // (no‑op if already correct)
        // This call is safe even if called multiple times.
        //
        // Note: The reset logic is performed earlier in `applicationDidFinishLaunching`.
        //
        // ---
        // Added methods for resetting defaults on first run / version change.
        // See `resetStasisPreferencesIfNeeded()` below.

        menu = menuBuilder.buildMenu()
        menu.delegate = self
        statusBarManager.setMenu(menu)
        observeMenuSettingsChanges()
    }

    private func observeMenuSettingsChanges() {
        settingsObservation = Task { [weak self] in
            for await _ in Defaults.updates(
                [
                    .showPowerSource, .showTimeTillDischarge,
                    .showBatteryCycleCount,
                    .showBatteryHealth, .showBatteryTemperature, .showUptime,
                    .showBatteryMode, .showInternalPower, .showExternalPower,
                    .showPowerDistribution, .showSessionEnergy,
                    .showTwoDecimalPowerValues,
                    .showOutputPortsText, .outputVisualizationMode,
                    .manageCharging, .showAdvancedChargingControls,
                    .appLanguage, .showSignificantEnergyApps,
                ],
                initial: false
            ) {
                guard let self, !Task.isCancelled else { return }
                self.rebuildMenu()
            }
        }

        let viewModel = self.viewModel!
        adapterObservation = Task { [weak self] in
            while !Task.isCancelled {
                await Self.waitForObservationChange {
                    _ = viewModel.adapterConnected
                    _ = viewModel.shouldShowSessionEnergy
                }
                guard !Task.isCancelled else { break }
                let isAlive: Bool = {
                    guard let self else { return false }
                    self.rebuildMenu()
                    return true
                }()
                guard isAlive else { break }
            }
        }

        let significantEnergyService = self.significantEnergyService!
        significantEnergyObservation = Task { [weak self] in
            while !Task.isCancelled {
                await Self.waitForObservationChange {
                    _ = significantEnergyService.apps
                }
                guard !Task.isCancelled else { break }
                let isAlive: Bool = {
                    guard let self else { return false }
                    self.rebuildMenu()
                    return true
                }()
                guard isAlive else { break }
            }
        }

        if let didWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(didWakeObserver)
        }
        if let willSleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(willSleepObserver)
        }
        willSleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                let dashboard = DashboardTelemetry.shared
                dashboard.prepareForSleep()
                Task { await dashboard.flush() }
            }
        }
        didWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.batteryService?.invalidateAfterWake()
                DashboardTelemetry.shared.resumeAfterWake()
                self.chargeManager?.forceSyncSettings()
                self.batteryService?.scheduleSinglePoll()
            }
        }
    }

    private static func waitForObservationChange(_ track: @MainActor () -> Void) async {
        let gate = ObservationContinuationGate()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                gate.store(continuation)
                withObservationTracking {
                    track()
                } onChange: {
                    Task { @MainActor in
                        gate.resume()
                    }
                }
            }
        } onCancel: {
            gate.resume()
        }
    }

    private nonisolated final class ObservationContinuationGate: @unchecked Sendable {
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

    private func rebuildMenu() {
        guard !isMenuOpen else {
            needsMenuRebuild = true
            return
        }
        menuBuilder.populateMenu(menu)
        needsMenuRebuild = false
    }

    enum AppLaunchState {
        case firstRun
        case updated
        case unchanged
    }

    // MARK: - First‑run / version‑upgrade preferences reset

    private func resetStasisPreferencesIfNeeded() -> AppLaunchState {
        // Bundle identifier for the app (fallback to known identifier)
        _ = Bundle.main.bundleIdentifier ?? "com.dinanathdash.stasis"
        // Current app version
        let currentVersion =
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                ?? ""
        // If this is the first launch, just record it
        if Defaults[.firstRun] {
            Defaults[.firstRun] = false
            Defaults[.storedAppVersion] = currentVersion
            return .firstRun
        } else if Defaults[.storedAppVersion] != currentVersion {
            // App was updated, just record the new version without wiping preferences
            Defaults[.storedAppVersion] = currentVersion
            return .updated
        }
        return .unchanged
    }

    func menuWillOpen(_: NSMenu) {
        isMenuOpen = true
        viewModel.menuWillOpen()
    }

    func menuDidClose(_: NSMenu) {
        isMenuOpen = false
        if needsMenuRebuild {
            rebuildMenu()
        }
        viewModel.menuDidClose()
    }

    func forceSyncSettings() {
        chargeManager?.forceSyncSettings()
    }
}
