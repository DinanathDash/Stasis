import AppKit
import ServiceManagement
import SwiftUI

enum AppResetHelper {
    @MainActor
    static func resetAllPreferences() async {
        // Uninstall the helper daemon (this handles SMC reset internally)
        do {
            try await ChargingHelperManager.shared.uninstall()
        } catch {
            print("Failed to uninstall charging helper: \(error)")
        }

        // Disable launch at login and actively unregister to clear OS cache
        LaunchAtLoginService.shared.setLaunchAtLogin(false)
        try? await SMAppService.mainApp.unregister()

        // Remove all persisted defaults for this app bundle
        let bundleID = Bundle.main.bundleIdentifier ?? "com.dinanathdash.stasis"
        UserDefaults.standard.removePersistentDomain(forName: bundleID)

        // Reset system permissions (Accessibility, Background Items, etc.) to force OS cache flush
        let tccProcess = Process()
        tccProcess.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        tccProcess.arguments = ["reset", "All", bundleID]
        tccProcess.standardOutput = FileHandle.nullDevice
        tccProcess.standardError = FileHandle.nullDevice

        await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                do {
                    try tccProcess.run()
                    tccProcess.waitUntilExit()
                } catch {
                    return
                }
            }.value
        } onCancel: {
            if tccProcess.isRunning {
                tccProcess.terminate()
            }
        }
    }
}

struct SidebarBottomButtonsView: View {
    @Binding var showLanguageDialog: Bool
    @Binding var showHelperDialog: Bool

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

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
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
            Task { @MainActor in
                await AppResetHelper.resetAllPreferences()
                NSAlert.show(
                    title: String(localized: "Preferences Reset"),
                    message: String(localized: "All preferences have been successfully restored to their defaults. The app will now restart.")
                )
                AppRestartHelper.restartApp()
            }
        }
    }
}
