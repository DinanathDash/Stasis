import Foundation
import os.log
import ServiceManagement

enum ChargingHelperStatus {
    case notInstalled
    case requiresApproval
    case installed
}

/// Thread-safe, cancellation-safe gate that resumes a `CheckedContinuation` at most once
/// across XPC reply blocks, error handlers, timeouts, and task cancellation.
private nonisolated final class XPCCallGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var pendingValue: T?
    private var isFinished = false

    func attach(_ continuation: CheckedContinuation<T, Never>, timeout: Duration, timeoutValue: T) {
        lock.lock()
        if isFinished, let pendingValue {
            lock.unlock()
            continuation.resume(returning: pendingValue)
            return
        }
        self.continuation = continuation
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            self?.finish(returning: timeoutValue)
        }
        self.timeoutTask = timer
        lock.unlock()
    }

    func finish(returning value: T) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        pendingValue = value
        let cont = continuation
        let timer = timeoutTask
        continuation = nil
        timeoutTask = nil
        lock.unlock()

        timer?.cancel()
        cont?.resume(returning: value)
    }
}

private nonisolated final class XPCThrowingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var pendingResult: Result<Void, Error>?
    private var isFinished = false

    func attach(_ continuation: CheckedContinuation<Void, Error>, timeout: Duration, timeoutError: Error) {
        lock.lock()
        if isFinished, let pendingResult {
            lock.unlock()
            continuation.resume(with: pendingResult)
            return
        }
        self.continuation = continuation
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            self?.finish(throwing: timeoutError)
        }
        self.timeoutTask = timer
        lock.unlock()
    }

    func finish() {
        complete(with: .success(()))
    }

    func finish(throwing error: Error) {
        complete(with: .failure(error))
    }

    private func complete(with result: Result<Void, Error>) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        pendingResult = result
        let cont = continuation
        let timer = timeoutTask
        continuation = nil
        timeoutTask = nil
        lock.unlock()

        timer?.cancel()
        cont?.resume(with: result)
    }
}

@MainActor
@Observable
class ChargingHelperManager {
    static let shared = ChargingHelperManager()

    private static let machServiceName = "com.dinanathdash.stasis.charging-helper"
    private static let plistName = "com.dinanathdash.stasis.charging-helper.plist"

    private var service: SMAppService
    @ObservationIgnored private nonisolated(unsafe) var connection: NSXPCConnection?
    @ObservationIgnored private nonisolated(unsafe) var upgradeTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var livenessTask: Task<Void, Never>?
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

    deinit {
        upgradeTask?.cancel()
        livenessTask?.cancel()
        connection?.invalidate()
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

        let plistName = Self.plistName
        upgradeTask = Task { [weak self] in
            defer { self?.upgradeTask = nil }
            do {
                try await Task.detached(priority: .utility) {
                    try? await SMAppService.daemon(plistName: plistName).unregister()

                    // IMPORTANT: backgroundtaskmanagementd (BTM) caches the previous daemon's
                    // code signature and throws errSecCSReqFailed (-67028) if re-registered immediately.
                    try await Task.sleep(for: .seconds(1.5))
                    try Task.checkCancellation()

                    try SMAppService.daemon(plistName: plistName).register()
                }.value

                guard let self, !Task.isCancelled else { return }
                self.service = SMAppService.daemon(plistName: plistName)
                self.logger.info("Force upgrade register successful")
                self.refreshStatus()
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
        livenessTask?.cancel()
        livenessTask = nil

        // Reset the SMC to its default state before uninstalling so the Mac isn't stuck at 80%
        let resetGate = XPCCallGate<Bool>()
        await withTaskCancellationHandler {
            _ = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                resetGate.attach(continuation, timeout: .seconds(2), timeoutValue: true)

                guard let helper = getHelper(errorHandler: { _ in
                    resetGate.finish(returning: true)
                }) else {
                    resetGate.finish(returning: true)
                    return
                }

                helper.resetToDefaults { _, _ in
                    resetGate.finish(returning: true)
                }
            }
        } onCancel: {
            resetGate.finish(returning: true)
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
            livenessTask?.cancel()
            livenessTask = Task { [weak self] in
                guard let self, !(await self.checkLiveness()), !Task.isCancelled else { return }
                self.logger.warning("Charging helper is registered but not responding")
            }
        case .requiresApproval: helperStatus = .requiresApproval
        default: helperStatus = .notInstalled
        }
    }

    private func checkLiveness() async -> Bool {
        let gate = XPCCallGate<Bool>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation, timeout: .seconds(3), timeoutValue: false)

                guard let helper = getHelper(errorHandler: { _ in
                    gate.finish(returning: false)
                }) else {
                    gate.finish(returning: false)
                    return
                }

                helper.ping { success in
                    gate.finish(returning: success)
                }
            }
        } onCancel: {
            gate.finish(returning: false)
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
        livenessTask?.cancel()
        livenessTask = nil
        connection?.invalidate()
        connection = nil
    }

    func setLowPowerMode(_ enabled: Bool) async throws {
        let gate = XPCThrowingGate()
        let timeoutError = NSError(
            domain: "ChargingHelperManager",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "Timed out setting Low Power Mode"]
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.attach(continuation, timeout: .seconds(15), timeoutError: timeoutError)

                guard let helper = getHelper(errorHandler: { error in
                    gate.finish(throwing: error)
                }) else {
                    gate.finish(throwing: NSError(
                        domain: "ChargingHelperManager",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Helper not available"]
                    ))
                    return
                }

                helper.setLowPowerMode(enabled: enabled) { success, errorMessage in
                    if success {
                        gate.finish()
                    } else {
                        gate.finish(throwing: NSError(
                            domain: "ChargingHelperManager",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Unknown error"]
                        ))
                    }
                }
            }
        } onCancel: {
            gate.finish(throwing: CancellationError())
        }
    }
}
