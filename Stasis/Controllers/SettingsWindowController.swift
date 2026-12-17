import AppKit
import smc_power
import SwiftUI

@MainActor
class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let capabilities: DeviceCapabilities
    private let chargeManager: ChargeManager

    init(capabilities: DeviceCapabilities, chargeManager: ChargeManager) {
        self.capabilities = capabilities
        self.chargeManager = chargeManager
    }

    func showSettings() {
        if let existingWindow = window {
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let settingsView = SettingsView(
            capabilities: capabilities
        )
        .environment(chargeManager)

        let hostingController = NSHostingController(rootView: settingsView)

        let newWindow = NSWindow(contentViewController: hostingController)
        newWindow.title = String(localized: "Stasis Settings")
        newWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        newWindow.titleVisibility = .visible
        newWindow.titlebarAppearsTransparent = false
        newWindow.toolbarStyle = .automatic
        newWindow.isMovableByWindowBackground = true
        newWindow.minSize = NSSize(width: 750, height: 540)
        newWindow.setContentSize(NSSize(width: 750, height: 540))
        newWindow.isReleasedWhenClosed = false
        newWindow.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary]

        newWindow.center() // Center on first launch before autosave name overrides with saved frame
        newWindow.setFrameAutosaveName("SettingsWindow")

        newWindow.delegate = self
        window = newWindow

        newWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closedWindow = notification.object as? NSWindow, closedWindow === window else {
            return
        }
        closedWindow.contentViewController = nil
        window = nil
    }
}
