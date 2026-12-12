import Foundation
import os.log
import ServiceManagement

enum ChargingHelperStatus {
    case notInstalled
    case requiresApproval
    case installed
}

/// Resumes a `CheckedContinuation` at most once, guarding against concurrent XPC
/// error handlers, reply blocks, or timeouts firing twice.
private nonisolated final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var isResumed = false
    private let continuation: CheckedContinuation<T, Never>

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        guard !isResumed else {
            lock.unlock()
            return
        }
        isResumed = true
        lock.unlock()
        continuation.resume(returning: value)
    }
}

private nonisolated extension ResumeOnce where T == Void {
    func resume() {
        resume(returning: ())
    }
}

private nonisolated final class ResumeThrowingOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var isResumed = false
    private let continuation: CheckedContinuation<Void, Error>

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func resume() {
        lock.lock()
        guard !isResumed else {
            lock.unlock()
            return
        }
        isResumed = true
        lock.unlock()
        continuation.resume()
    }

    func resume(throwing error: Error) {
        lock.lock()
        guard !isResumed else {
            lock.unlock()
            return
        }
        isResumed = true
        lock.unlock()
        continuation.resume(throwing: error)
    }
}

@MainActor
@Observable
class ChargingHelperManager {
    static let shared = ChargingHelperManager()

    private static let machServiceName = "com.dinanathdash.stasis.charging-helper"
    private static let plistName = "com.dinanathdash.stasis.charging-helper.plist"

    private var service: SMAppService
    private var connection: NSXPCConnection?
    private var upgradeTask: Task<Void, Never>?
    private let logger = StasisLog(category: "ChargingHelperManager")

    private(set) var helperStatus: ChargingHelperStatus

    var isInstalled: Bool {
        helperStatus == .installed
    }

    private init() {
        service = SMAppService.daemon(plistName: Self.plistName)
        switch SMAppService.daemon(plistName: Self.plistName).status {
        case .enabled: helperStatus = .installed
        case .requiresApproval: helperStatus = .requiresApproval
        default: helperStatus = .notInstalled
        }
    }

    func install() throws {
        logger.info("Registering charging helper daemon")

        let currentStatus = SMAppService.daemon(plistName: Self.plistName).status
        if currentStatus == .enabled || currentStatus == .requiresApproval {
            refreshStatus()
            return
        }

        do {
            try service.register()
        } catch {
            // register() commonly throws "Operation not permitted" while macOS
            // processes the background item notification, even though the
            // registration advanced to requiresApproval or enabled.
            let updatedStatus = SMAppService.daemon(plistName: Self.plistName).status
            if updatedStatus != .enabled, updatedStatus != .requiresApproval {
                throw error
            }
        }

        refreshStatus()
    }

    func forceUpgrade() throws {
        logger.info("Force upgrading charging helper daemon")
        upgradeTask?.cancel()
        disconnect()
        try? service.unregister()

        // IMPORTANT: backgroundtaskmanagementd (BTM) has a notorious bug on macOS 13+
        // where it aggressively caches the code signature of the previous daemon.
        // If we register() too quickly after unregister(), BTM will throw errSecCSReqFailed (-67028)
        // because its cache is in a race condition.
        // We MUST wait at least 1.0 second before registering the new one.
        // To avoid blocking the main thread during app launch, we do this asynchronously.
        upgradeTask = Task { [weak self] in
            defer { self?.upgradeTask = nil }
            do {
                try await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }

                // Re-instantiate to clear internal SMAppService state
                let newService = SMAppService.daemon(plistName: Self.plistName)
                try newService.register()

                self?.service = newService
                self?.logger.info("Force upgrade register successful")
                self?.refreshStatus()
            } catch is CancellationError {
                return
            } catch {
                self?.logger.error("Force upgrade register failed: \(error.localizedDescription)")
                self?.refreshStatus()
            }
        }
    }

    func uninstall() async throws {
        logger.info("Unregistering charging helper daemon")
        upgradeTask?.cancel()
        upgradeTask = nil
        // Reset the SMC to its default state before uninstalling so the Mac isn't stuck at 80%
        if let helper = getHelper(errorHandler: { _ in }) {
            // Wait briefly for the reset to complete before we destroy the daemon, without
            // blocking the main thread the way a DispatchSemaphore wait would.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let once = ResumeOnce(continuation)
                helper.resetToDefaults { _, _ in once.resume() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    once.resume()
                }
            }
        }

        disconnect()
        try await service.unregister()
        helperStatus = .notInstalled

        // Force the UI toggle off since the helper is gone
        UserDefaults.standard.set(false, forKey: "manageCharging")
    }

    func refreshStatus() {
        let currentStatus = SMAppService.daemon(plistName: Self.plistName).status
        switch currentStatus {
        case .enabled:
            helperStatus = .installed
            Task { [weak self] in
                guard let self, !(await self.checkLiveness()) else { return }
                self.logger.warning("Charging helper is registered but not responding")
            }
        case .requiresApproval: helperStatus = .requiresApproval
        default: helperStatus = .notInstalled
        }
    }

    private func checkLiveness() async -> Bool {
        return await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            guard let helper = getHelper(errorHandler: { _ in
                once.resume(returning: false)
            }) else {
                once.resume(returning: false)
                return
            }

            helper.ping { success in
                once.resume(returning: success)
            }
        }
    }

    func getHelper(errorHandler: @escaping @Sendable (Error) -> Void) -> ChargingHelperProtocol? {
        if connection == nil {
            connect()
        }
        guard let connection else { return nil }
        return connection.remoteObjectProxyWithErrorHandler(errorHandler)
            as? ChargingHelperProtocol
    }

    private func connect() {
        logger.info("Setting up XPC connection to charging helper daemon")
        let newConnection = NSXPCConnection(
            machServiceName: Self.machServiceName
        )
        newConnection.remoteObjectInterface = NSXPCInterface(
            with: ChargingHelperProtocol.self
        )

        newConnection.invalidationHandler = { [weak self, weak newConnection] in
            Task { @MainActor in
                guard let self, let newConnection, self.connection === newConnection else { return }
                self.logger.warning("Charging helper XPC connection invalidated")
                self.connection = nil
            }
        }

        newConnection.interruptionHandler = { [weak self, weak newConnection] in
            Task { @MainActor in
                guard let self, let newConnection, self.connection === newConnection else { return }
                self.logger.warning("Charging helper XPC connection interrupted")
                newConnection.invalidate()
                self.connection = nil
            }
        }

        newConnection.resume()
        connection = newConnection
    }

    func disconnect() {
        connection?.invalidate()
        connection = nil
    }

    func setLowPowerMode(_ enabled: Bool) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            let once = ResumeThrowingOnce(continuation)
            guard let helper = getHelper(errorHandler: { error in
                once.resume(throwing: error)
            }) else {
                once.resume(throwing: NSError(domain: "ChargingHelperManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Helper not available"]))
                return
            }

            helper.setLowPowerMode(enabled: enabled) { success, errorMessage in
                if success {
                    once.resume()
                } else {
                    once.resume(throwing: NSError(domain: "ChargingHelperManager", code: 2, userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Unknown error"]))
                }
            }
        }
    }
}
