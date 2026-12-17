import AppKit
import ServiceManagement
import SwiftUI

private nonisolated final class ResetProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func run(_ process: Process) -> Bool {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return false
        }
        self.process = process
        do {
            try process.run()
            lock.unlock()
            return true
        } catch {
            self.process = nil
            lock.unlock()
            return false
        }
    }

    func terminate() {
        lock.lock()
        cancelled = true
        let running = process
        lock.unlock()
        if let running, running.isRunning {
            running.terminate()
        }
    }
}

enum AppResetHelper {
    @MainActor
    static func resetAllPreferences() async {
        // Uninstall the helper daemon (this handles SMC reset internally)
        do {
            try await ChargingHelperManager.shared.uninstall()
        } catch {
            StasisLogger.error("Failed to uninstall charging helper: \(error.localizedDescription)")
        }

        // Disable launch at login and actively unregister to clear OS cache
        LaunchAtLoginService.shared.setLaunchAtLogin(false)
        try? await SMAppService.mainApp.unregister()

        // Remove all persisted defaults for this app bundle
        let bundleID = Bundle.main.bundleIdentifier ?? "com.dinanathdash.stasis"
        UserDefaults.standard.removePersistentDomain(forName: bundleID)

        // Reset system permissions (Accessibility, Background Items, etc.) to force OS cache flush
        let processBox = ResetProcessBox()
        await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                let tccProcess = Process()
                tccProcess.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                tccProcess.arguments = ["reset", "All", bundleID]
                tccProcess.standardOutput = FileHandle.nullDevice
                tccProcess.standardError = FileHandle.nullDevice

                let timeoutItem = DispatchWorkItem {
                    processBox.terminate()
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5, execute: timeoutItem)

                guard processBox.run(tccProcess) else {
                    timeoutItem.cancel()
                    return
                }
                tccProcess.waitUntilExit()
                timeoutItem.cancel()
            }.value
        } onCancel: {
            processBox.terminate()
        }
    }
}

struct SidebarBottomButtonsView: View {
    @Binding var showLanguageDialog: Bool
    @Binding var showHelperDialog: Bool
    @State private var isResetting = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 8) {
            bottomButton(
                imageName: "SidebarIconLanguage",
                helpText: "Change display language...",
                accessibilityLabel: "Language"
            ) {
                showLanguageDialog = true
            }

            bottomButton(
                imageName: "SidebarIconPermission",
                helpText: "Manage privileged helper daemon...",
                accessibilityLabel: "Manage privileged helper daemon..."
            ) {
                showHelperDialog = true
            }

            bottomButton(
                imageName: "SidebarIconReset",
                helpText: "Reset all preferences",
                accessibilityLabel: "Reset"
            ) {
                presentResetAlert()
            }
            .disabled(isResetting)

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }

    private func bottomButton(
        imageName: String,
        helpText: LocalizedStringKey,
        accessibilityLabel: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(imageName)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 28, height: 28)
                .clipShape(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(accessibilityLabel)
    }

    private func presentResetAlert() {
        guard !isResetting else { return }
        let alert = NSAlert()
        alert.icon = NSImage(named: "AppIcon")
        alert.messageText = String(localized: "Reset All Preferences?")
        alert.informativeText = String(
            localized: "All preferences will be restored to their defaults and Stasis will restart immediately."
        )
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Reset and Restart"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        alert.window.level = .screenSaver
        alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
        }

        NSSound.beep()
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            isResetting = true
            resetTask = Task { @MainActor in
                defer {
                    isResetting = false
                    resetTask = nil
                }
                await AppResetHelper.resetAllPreferences()
                guard !Task.isCancelled else { return }
                NSAlert.show(
                    title: String(localized: "Preferences Reset"),
                    message: String(localized: "All preferences have been successfully restored to their defaults. The app will now restart.")
                )
                AppRestartHelper.restartApp()
            }
        }
    }
}
