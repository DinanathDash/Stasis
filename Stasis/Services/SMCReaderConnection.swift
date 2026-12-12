import Foundation
import os.log

@MainActor
class SMCReaderConnection {
    private var connection: NSXPCConnection?
    private let serviceName: String
    private let logger = StasisLog(category: "SMCReaderConnection")

    private var reconnectAttempts = 0
    private var reconnectTask: Task<Void, Never>?
    private static let maxReconnectAttempts = 5
    private static let baseReconnectDelay: TimeInterval = 1.0

    init(serviceName: String) {
        self.serviceName = serviceName
    }

    func getHelper(errorHandler: @escaping @Sendable (Error) -> Void) -> HelperProtocol? {
        guard let connection else { return nil }
        return connection.remoteObjectProxyWithErrorHandler(errorHandler)
            as? HelperProtocol
    }

    func connect() {
        logger.info("Setting up XPC connection to \(self.serviceName)")
        disconnect()
        let newConnection = NSXPCConnection(serviceName: serviceName)
        newConnection.remoteObjectInterface = NSXPCInterface(
            with: HelperProtocol.self
        )

        newConnection.invalidationHandler = { [weak self, weak newConnection] in
            Task { @MainActor in
                guard let self, let newConnection, self.connection === newConnection else { return }
                self.logger.error("XPC connection invalidated")
                self.connection = nil
                self.reconnectTask?.cancel()
                self.reconnectTask = nil
            }
        }

        newConnection.interruptionHandler = { [weak self, weak newConnection] in
            Task { @MainActor in
                guard let self, let newConnection, self.connection === newConnection else { return }
                self.logger.warning("XPC connection interrupted")
                newConnection.invalidate()
                self.connection = nil
                self.scheduleReconnect()
            }
        }

        newConnection.resume()
        connection = newConnection
        reconnectAttempts = 0
        logger.info("XPC connection resumed")
    }

    private func scheduleReconnect() {
        guard reconnectAttempts < Self.maxReconnectAttempts else {
            logger.error(
                "Exceeded max reconnect attempts (\(Self.maxReconnectAttempts)), giving up"
            )
            return
        }

        reconnectTask?.cancel()
        reconnectAttempts += 1
        let delay =
            Self.baseReconnectDelay * pow(2.0, Double(reconnectAttempts - 1))
        logger.info(
            "Scheduling reconnect attempt \(self.reconnectAttempts) in \(delay)s"
        )

        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    func disconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        connection?.invalidate()
        connection = nil
    }
}
