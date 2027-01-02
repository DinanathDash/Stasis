import Foundation

actor PowerHistoryStore {
    private typealias Sample = PowerHistory.Sample
    private let directory: URL
    private var savedHours: [Int: [Sample]] = [:]
    private var newestRevision: UInt64?

    init(directory: URL = URL.applicationSupportDirectory
        .appending(path: Bundle.main.bundleIdentifier ?? "com.dinanathdash.stasis")
        .appending(path: "PowerHistory-v1")) {
        self.directory = directory
    }

    func load(now: Date = .now) throws -> [PowerHistory.Sample] {
        try prepareDirectory()
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey]
        )
        let cutoff = now.addingTimeInterval(-PowerHistory.retention)
        var hours: [Int: [Sample]] = [:]
        for file in files where file.pathExtension == "plist" {
            guard let hour = Int(file.deletingPathExtension().lastPathComponent),
                  file.lastPathComponent == "\(hour).plist" else { continue }
            guard (Self.hour(cutoff)...Self.hour(now)).contains(hour),
                  let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= 4 * 1024 * 1024 else {
                try FileManager.default.removeItem(at: file)
                continue
            }
            let data = try Data(contentsOf: file)
            // A damaged hour is a gap. Keep other hours and let genuine I/O failures reach the UI.
            guard let samples = try? PropertyListDecoder().decode([Sample].self, from: data),
                  samples.allSatisfy({ Self.valid($0, in: hour) }),
                  zip(samples, samples.dropFirst()).allSatisfy({ $0.date < $1.date }) else {
                try FileManager.default.removeItem(at: file)
                continue
            }
            let current = samples.filter { $0.date >= cutoff && $0.date <= now }
            if current.isEmpty {
                try FileManager.default.removeItem(at: file)
            } else {
                if current.count != samples.count { try write(current, to: file) }
                hours[hour] = current
            }
        }
        savedHours = hours
        return hours.keys.sorted().flatMap { hours[$0] ?? [] }
    }

    func save(_ samples: [PowerHistory.Sample], revision: UInt64, now: Date = .now) throws {
        // A sleep or quit checkpoint can reach the actor before a previously scheduled periodic save.
        if let newestRevision, revision <= newestRevision { return }
        newestRevision = revision
        if !FileManager.default.fileExists(atPath: directory.path) {
            try prepareDirectory()
            savedHours.removeAll()
        }

        let cutoff = now.addingTimeInterval(-PowerHistory.retention)
        let current = samples.lazy.filter { $0.date >= cutoff && $0.date <= now }
        let hours = Dictionary(grouping: current) { Self.hour($0.date) }
        // Only the active hour and the moving 24-hour boundary normally need rewriting.
        for (hour, readings) in hours where readings != savedHours[hour] {
            try write(readings, to: directory.appending(path: "\(hour).plist"))
            savedHours[hour] = readings
        }
        for hour in savedHours.keys where hours[hour] == nil {
            do {
                try FileManager.default.removeItem(at: directory.appending(path: "\(hour).plist"))
            } catch CocoaError.fileNoSuchFile {
                // A user may already have removed this hour from disk.
            }
            savedHours.removeValue(forKey: hour)
        }
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }

    private func write(_ samples: [Sample], to file: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(samples).write(to: file, options: .atomic)
    }

    private static func hour(_ date: Date) -> Int {
        Int(floor(date.timeIntervalSinceReferenceDate / 3600))
    }

    private static func valid(_ sample: Sample, in hour: Int) -> Bool {
        guard floor(sample.date.timeIntervalSinceReferenceDate / 3600) == Double(hour) else { return false }
        let percentages = [sample.chargePercent, sample.hardwarePercent, sample.reportedHealthPercent,
                           sample.estimatedHealthPercent]
        let readings = [sample.temperatureCelsius, sample.macWatts, sample.adapterWatts, sample.batteryWatts,
                        sample.outputWatts]
        return percentages.allSatisfy { $0.map { (0...100).contains($0) } ?? true }
            && readings.allSatisfy { $0?.isFinite ?? true }
    }
}
