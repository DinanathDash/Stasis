import AppKit
import Defaults
import Foundation
import Observation
import os.log

private nonisolated final class ProcessHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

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

@MainActor
@Observable
class SignificantEnergyService {
    private(set) var apps: [SignificantEnergyApp] = []

    private let threshold: Double = 1.0
    @ObservationIgnored private nonisolated(unsafe) var openMenuTask: Task<Void, Never>?
    private let logger = StasisLog(category: "SignificantEnergyService")

    init() {}

    func startOpenMenuPolling() {
        stopOpenMenuPolling()
        guard Defaults[.showSignificantEnergyApps] else {
            if !apps.isEmpty {
                apps = []
            }
            return
        }
        openMenuTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                guard !Task.isCancelled, Defaults[.showSignificantEnergyApps] else { break }
                do {
                    try await Task.sleep(for: .seconds(3))
                } catch {
                    break
                }
            }
        }
    }

    func stopOpenMenuPolling() {
        openMenuTask?.cancel()
        openMenuTask = nil
    }

    func refresh() async {
        guard Defaults[.showSignificantEnergyApps] else {
            if !apps.isEmpty {
                apps = []
            }
            return
        }
        let pidPowers = await fetchTopPowerMetrics()
        guard !Task.isCancelled else { return }
        let filteredApps = filterAndBuildApps(from: pidPowers)
        if apps != filteredApps {
            apps = filteredApps
        }
    }

    private func fetchTopPowerMetrics() async -> [(pid_t, Double)] {
        let handle = ProcessHandle()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/top")
                process.arguments = [
                    "-l", "2", "-s", "0", "-stats", "pid,power", "-o", "power",
                    "-n", "15",
                ]

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice

                let timeoutItem = DispatchWorkItem {
                    handle.terminate()
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5, execute: timeoutItem)

                guard handle.run(process) else {
                    timeoutItem.cancel()
                    try? pipe.fileHandleForReading.close()
                    return []
                }

                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                try? pipe.fileHandleForReading.close()
                process.waitUntilExit()
                timeoutItem.cancel()

                guard !Task.isCancelled,
                      !handle.wasCancelled,
                      process.terminationStatus == 0,
                      let output = String(data: data, encoding: .utf8)
                else {
                    return []
                }
                return Self.parseTopOutput(output)
            }.value
        } onCancel: {
            handle.terminate()
        }
    }

    nonisolated static func parseTopOutput(_ output: String) -> [(pid_t, Double)] {
        let components = output.components(separatedBy: "PID")
        guard let lastSection = components.last else { return [] }

        var results: [(pid_t, Double)] = []
        let lines = lastSection.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("POWER") {
                continue
            }
            let tokens = trimmed.components(separatedBy: .whitespaces).filter {
                !$0.isEmpty
            }
            guard tokens.count >= 2,
                  let pid = pid_t(tokens[0]),
                  let power = Double(tokens[1])
            else {
                continue
            }
            results.append((pid, power))
        }
        return results
    }

    private func filterAndBuildApps(from pidPowers: [(pid_t, Double)])
        -> [SignificantEnergyApp]
    {
        var results: [SignificantEnergyApp] = []
        var seenBundleIDs: Set<String> = []

        for (pid, power) in pidPowers {
            guard power >= threshold else { continue }
            guard let app = NSRunningApplication(processIdentifier: pid) else {
                continue
            }

            // Filter out system background daemons and helper services
            guard app.activationPolicy == .regular || app.activationPolicy == .accessory else {
                continue
            }

            // Skip our own app
            if let bundleID = app.bundleIdentifier,
               bundleID == Bundle.main.bundleIdentifier
            {
                continue
            }

            guard let name = app.localizedName, !name.isEmpty else { continue }

            if let bundleID = app.bundleIdentifier {
                if seenBundleIDs.contains(bundleID) {
                    continue
                }
                seenBundleIDs.insert(bundleID)
            }

            let energyApp = SignificantEnergyApp(
                id: pid,
                pid: pid,
                name: name,
                bundleIdentifier: app.bundleIdentifier,
                powerScore: power,
                icon: app.icon
            )
            results.append(energyApp)
        }

        return results.sorted { $0.powerScore > $1.powerScore }
    }

    deinit {
        openMenuTask?.cancel()
    }
}
