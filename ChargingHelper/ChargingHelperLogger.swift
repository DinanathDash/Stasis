import Foundation
import os.log

public final class ChargingHelperLogger: @unchecked Sendable {
    public static let shared = ChargingHelperLogger()

    private let logURL = URL(fileURLWithPath: "/tmp/stasis-charging-helper.log")
    private let maxFileSize: UInt64 = 2 * 1024 * 1024
    private let queue = DispatchQueue(label: "com.dinanathdash.stasis.charging-helper.logger", qos: .utility)
    private var fileHandle: FileHandle?
    private var currentFileSize: UInt64 = 0
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    deinit {
        let handle = fileHandle
        queue.async {
            try? handle?.synchronize()
            try? handle?.close()
        }
    }

    public static func log(_ message: String) {
        shared.record(message: message)
    }

    public static func info(_ message: String) {
        shared.record(message: "[INFO] \(message)")
    }

    public static func warn(_ message: String) {
        shared.record(message: "[WARN] \(message)")
    }

    public static func error(_ message: String) {
        shared.record(message: "[ERROR] \(message)")
    }

    public static func debug(_ message: String) {
        shared.record(message: "[DEBUG] \(message)")
    }

    public func record(message: String) {
        let now = Date()
        queue.async { [weak self] in
            guard let self else { return }
            let formattedDate = self.dateFormatter.string(from: now)
            let line = "[\(formattedDate)] [ChargingHelper] \(message)\n"
            fputs(line, stderr)
            guard let data = line.data(using: .utf8) else { return }
            self.writeLog(data)
        }
    }

    private func writeLog(_ data: Data) {
        let fm = FileManager.default
        if currentFileSize + UInt64(data.count) > maxFileSize {
            try? fileHandle?.close()
            fileHandle = nil
            currentFileSize = 0
            try? fm.removeItem(at: logURL)
        }

        if fileHandle == nil {
            if !fm.fileExists(atPath: logURL.path) {
                fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            if let handle = try? FileHandle(forWritingTo: logURL) {
                _ = try? handle.seekToEnd()
                fileHandle = handle
                currentFileSize = ((try? fm.attributesOfItem(atPath: logURL.path)[.size]) as? UInt64) ?? 0
            }
        }

        guard let fileHandle else { return }
        do {
            try fileHandle.write(contentsOf: data)
            currentFileSize += UInt64(data.count)
        } catch {
            try? fileHandle.close()
            self.fileHandle = nil
        }
    }

    public static func flush() {
        shared.queue.sync {
            try? shared.fileHandle?.synchronize()
        }
    }
}

public struct ChargingHelperLog: Sendable {
    public let category: String
    private let osLogger: Logger

    public init(category: String, subsystem: String = "com.dinanathdash.stasis.charging-helper") {
        self.category = category
        self.osLogger = Logger(subsystem: subsystem, category: category)
    }

    public func info(_ message: String) {
        osLogger.info("\(message, privacy: .public)")
        ChargingHelperLogger.info("[\(category)] \(message)")
    }

    public func error(_ message: String) {
        osLogger.error("\(message, privacy: .public)")
        ChargingHelperLogger.error("[\(category)] \(message)")
    }

    public func warn(_ message: String) {
        osLogger.warning("\(message, privacy: .public)")
        ChargingHelperLogger.warn("[\(category)] \(message)")
    }

    public func warning(_ message: String) {
        warn(message)
    }

    public func debug(_ message: String) {
        osLogger.debug("\(message, privacy: .public)")
        ChargingHelperLogger.debug("[\(category)] \(message)")
    }

    public func fault(_ message: String) {
        osLogger.fault("\(message, privacy: .public)")
        ChargingHelperLogger.error("[\(category)] [FAULT] \(message)")
    }
}
