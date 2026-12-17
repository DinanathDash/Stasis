import Foundation
import os.log
import Security
import smc_power

let logger = ChargingHelperLog(category: "ServiceDelegate")

let battery: SMCBattery
let adapter: SMCAdapter
do {
    battery = try SMCBattery.probe()
    adapter = try SMCAdapter.probe()
} catch {
    logger.fault("Failed to probe SMC capabilities: \(error.localizedDescription)")
    ChargingHelperLogger.flush()
    exit(1)
}

final class ServiceDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    let helper: ChargingHelper
    private let connectionLock = NSLock()
    private var activeConnections = 0

    private var activeConnectionCount: Int {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        return activeConnections
    }

    init(helper: ChargingHelper) {
        self.helper = helper
    }

    func listener(
        _: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        // Validate the code signature of the connecting process
        let pid = newConnection.processIdentifier
        let attributes = [kSecGuestAttributePid: pid] as CFDictionary

        var guestCode: SecCode?
        let status = SecCodeCopyGuestWithAttributes(nil, attributes, [], &guestCode)
        guard status == errSecSuccess, let validCode = guestCode else {
            logger.error("Failed to get SecCode for connecting process (status: \(status))")
            return false
        }

        // Find the containing Stasis.app bundle
        var appURL = URL(fileURLWithPath: Bundle.main.bundlePath)
        while appURL.path != "/" && appURL.pathExtension != "app" {
            appURL = appURL.deletingLastPathComponent()
        }

        guard appURL.pathExtension == "app" else {
            logger.error("Failed to find containing Stasis.app bundle")
            return false
        }

        var appStaticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &appStaticCode) == errSecSuccess,
              let appCode = appStaticCode
        else {
            logger.error("Failed to create SecStaticCode for app bundle")
            return false
        }

        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(appCode, [], &requirement) == errSecSuccess,
              let validReq = requirement
        else {
            logger.error("Failed to copy Designated Requirement from app bundle")
            return false
        }

        // Check validity against the requirement
        let checkStatus = SecCodeCheckValidity(validCode, [], validReq)
        guard checkStatus == errSecSuccess else {
            logger.error("XPC connection rejected: Process does not match required code signature (status: \(checkStatus))")
            return false
        }

        logger.info("XPC connection accepted from valid Stasis process")

        connectionLock.lock()
        activeConnections += 1
        connectionLock.unlock()

        Task { @MainActor [weak self] in
            guard let self, self.activeConnectionCount > 0 else { return }
            ChargingPowerEvents.start()
        }

        newConnection.exportedInterface = NSXPCInterface(
            with: (any ChargingHelperProtocol).self
        )
        newConnection.exportedObject = helper

        newConnection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.connectionLock.lock()
            self.activeConnections = max(0, self.activeConnections - 1)
            let remaining = self.activeConnections
            self.connectionLock.unlock()

            guard remaining == 0 else {
                logger.info("Secondary XPC connection invalidated (\(remaining) active remaining).")
                return
            }

            logger.info("Last XPC connection invalidated. Resetting to safe defaults and stopping power events.")
            Task { @MainActor [weak self] in
                guard let self, self.activeConnectionCount == 0 else { return }
                ChargingPowerState.restoreDefaults()
                ChargingPowerEvents.stop()
            }
        }

        newConnection.resume()
        return true
    }
}

// ChargingHelper's own init already schedules ChargingPowerState.initialize() and
// ChargingPowerEvents.start() on the main actor — do not call them again here, or the PowerUI
// backend gets constructed twice and two near-simultaneous native-limit writes race each other.
let helper = ChargingHelper(battery: battery, adapter: adapter)
let delegate = ServiceDelegate(helper: helper)
let listener = NSXPCListener(
    machServiceName: "com.dinanathdash.stasis.charging-helper"
)
listener.delegate = delegate
listener.resume()

/// Setup graceful teardown
let termSource = DispatchSource.makeSignalSource(
    signal: SIGTERM,
    queue: DispatchQueue.main
)
termSource.setEventHandler {
    listener.invalidate()
    ChargingPowerState.restoreDefaults()
    ChargingPowerEvents.stop()
    ChargingHelperLogger.flush()
    exit(0)
}

termSource.resume()
signal(SIGTERM, SIG_IGN)

dispatchMain()
