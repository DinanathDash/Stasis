import Defaults
import Foundation
import Observation
import ServiceManagement

@MainActor
@Observable
final class LaunchAtLoginService {
    static let shared = LaunchAtLoginService(
        readStatus: { SMAppService.mainApp.status },
        register: { try SMAppService.mainApp.register() },
        unregister: { try SMAppService.mainApp.unregister() },
        saveEnabled: { Defaults[.launchAtLogin] = $0 }
    )

    private let logger = StasisLog(category: "LaunchAtLoginService")
    private let readStatus: () -> SMAppService.Status
    private let register: () throws -> Void
    private let unregister: () throws -> Void
    private let saveEnabled: (Bool) -> Void

    private(set) var status: SMAppService.Status
    private(set) var errorMessage: String?

    var isEnabled: Bool { status == .enabled }

    init(
        readStatus: @escaping () -> SMAppService.Status,
        register: @escaping () throws -> Void,
        unregister: @escaping () throws -> Void,
        saveEnabled: @escaping (Bool) -> Void
    ) {
        self.readStatus = readStatus
        self.register = register
        self.unregister = unregister
        self.saveEnabled = saveEnabled
        status = readStatus()
    }

    func reconcileAtLaunch(wasEnabled: Bool) {
        let current = readStatus()
        logger.info("Launch at login: saved=\(wasEnabled), macOS status=\(current.rawValue)")
        // Only recover a missing registration. An item awaiting approval belongs to macOS.
        if wasEnabled && current == .notRegistered {
            setLaunchAtLogin(true)
        } else {
            refresh()
        }
    }

    func refresh() {
        let current = readStatus()
        if status != current {
            status = current
            errorMessage = nil
        }
        // A failed status lookup must not erase the saved opt-in for the next launch.
        if current != .notFound { saveEnabled(isEnabled) }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        errorMessage = nil
        let current = readStatus()
        var failure: Error?
        do {
            if enabled && current != .enabled && current != .requiresApproval {
                try register()
            } else if !enabled && (current == .enabled || current == .requiresApproval) {
                try unregister()
            }
        } catch {
            failure = error
        }

        // Service Management can change status even when the request throws.
        refresh()
        if !enabled && status == .notFound { saveEnabled(false) }
        if status == .requiresApproval {
            if enabled { return }
        } else if isEnabled == enabled {
            return
        }

        errorMessage = failure?.localizedDescription ?? String(localized: "Could not update Launch at login.")
        logger.error(
            "Launch at login request (enabled: \(enabled)) ended with status \(status.rawValue): \(String(describing: failure))"
        )
    }
}
