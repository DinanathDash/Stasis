import AppKit
import SwiftUI

@MainActor
final class DashboardWindowController: NSObject, NSWindowDelegate {
    @Observable
    final class Visibility {
        var isVisible = false
    }

    private struct Content: View {
        let viewModel: MenuViewModel
        let visibility: Visibility

        var body: some View {
            DashboardView(viewModel: viewModel, isVisible: visibility.isVisible)
        }
    }

    private var window: NSWindow?
    private weak var batteryService: BatteryService?
    private let visibility = Visibility()
    private var pendingOcclusion: Task<Void, Never>?

    func showDashboard(viewModel: MenuViewModel, batteryService: BatteryService) {
        self.batteryService = batteryService
        let dashboard = window ?? makeWindow(viewModel: viewModel)
        window = dashboard
        if dashboard.isMiniaturized {
            dashboard.deminiaturize(nil)
        }
        NSApp.activate()
        dashboard.makeKeyAndOrderFront(nil)
        updateVisibility()
    }

    private func makeWindow(viewModel: MenuViewModel) -> NSWindow {
        let hostingController = NSHostingController(rootView: Content(viewModel: viewModel, visibility: visibility))
        hostingController.sizingOptions = [.minSize]
        let window = NSWindow(contentViewController: hostingController)
        Self.configureWindow(window, autosaveName: "DashboardWindow")
        window.delegate = self
        return window
    }

    static func configureWindow(_ window: NSWindow, autosaveName: String?) {
        window.title = String(localized: "Dashboard")
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .automatic
        window.isMovableByWindowBackground = true
        // The full-size content view includes the toolbar, unlike the SwiftUI layout below it.
        window.contentView?.heightAnchor.constraint(
            greaterThanOrEqualToConstant: DashboardLayout.minimumSize.height
        ).isActive = true
        window.setContentSize(NSSize(width: 1020, height: 700))
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary]
        window.center()
        if let autosaveName {
            window.setFrameAutosaveName(autosaveName)
        }
        enforceMinimumSize(of: window)
    }

    static func enforceMinimumSize(of window: NSWindow) {
        // Frames saved by earlier versions can be smaller than the current layout.
        let minimum = DashboardLayout.minimumSize
        window.minSize = minimum
        var frame = window.frame
        guard frame.width < minimum.width || frame.height < minimum.height else { return }
        let top = frame.maxY
        frame.size.width = max(frame.width, minimum.width)
        frame.size.height = max(frame.height, minimum.height)
        frame.origin.y = top - frame.height
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: false)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        updateVisibility()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        updateVisibility()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        updateVisibility()
    }

    private func updateVisibility() {
        pendingOcclusion?.cancel()
        pendingOcclusion = nil
        guard let window else { return }
        if window.isMiniaturized || !window.isVisible {
            setVisible(false)
        } else if window.occlusionState.contains(.visible) {
            setVisible(true)
        } else if visibility.isVisible {
            // Brief occlusions during window transitions should not end a telemetry session.
            pendingOcclusion = Task { [weak self, weak window] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                guard let self, let window, self.window === window,
                      !window.occlusionState.contains(.visible) else { return }
                self.setVisible(false)
            }
        }
    }

    private func setVisible(_ visible: Bool) {
        guard visibility.isVisible != visible else { return }
        visibility.isVisible = visible
        if visible {
            batteryService?.enableFastPolling(for: .dashboard)
        } else {
            batteryService?.disableFastPolling(for: .dashboard)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        pendingOcclusion?.cancel()
        pendingOcclusion = nil
        setVisible(false)
        window.delegate = nil
        window.contentViewController = nil
        self.window = nil
    }
}
