import XCTest
@testable import Stasis

@MainActor
final class PowerHistoryStoreTests: XCTestCase {
    private var start: Date { Date(timeIntervalSinceReferenceDate: 720_000_000) }

    private func testDirectory() -> URL {
        let root = ProcessInfo.processInfo.environment["STASIS_TEST_HISTORY_DIRECTORY"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: ".local-build/history-tests/storage")
        let directory = root.appending(path: UUID().uuidString)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }
        return directory
    }

    private func reading(_ percentage: Int) -> PowerTelemetry {
        var battery = BatteryMetrics()
        battery.batteryPercentage = percentage
        battery.hasPowerSourceData = true
        battery.externalConnected = true
        battery.hasPowerReading = true
        battery.batteryVoltage = 12
        battery.batteryCurrent = -0.25
        battery.batteryPower = -3
        battery.batteryTemperature = 31.5
        battery.calibratedBatteryHealth = 98
        battery.rawBatteryHealth = 96
        let adapter = AdapterMetrics(adapterConnected: true, adapterVoltage: 20, adapterCurrent: 0.6, adapterPower: 12)
        return PowerTelemetry(battery: battery, adapter: adapter)
    }

    func testRelaunchPreservesReadingsAndGapsWithoutJoiningNewLiveSamples() async throws {
        let directory = testDirectory()
        let store = PowerHistoryStore(directory: directory)
        let empty = try await store.load(now: start)
        XCTAssertTrue(empty.isEmpty)
        var history = PowerHistory()
        history.record(reading(73), at: start, uptime: 0)
        history.record(PowerTelemetry(battery: BatteryMetrics(), adapter: AdapterMetrics()),
                       at: start.addingTimeInterval(2), uptime: 2)
        history.record(reading(72), at: start.addingTimeInterval(10), uptime: 3)
        let now = start.addingTimeInterval(12)
        try await store.save(history.samples, revision: 1, now: now)

        let restored = try await PowerHistoryStore(directory: directory).load(now: now)
        XCTAssertEqual(restored, history.samples)
        XCTAssertEqual(restored.map(\.chargePercent), [73, nil, 72])
        guard restored.count == 3 else { return }
        XCTAssertNotEqual(restored[1].sessionID, restored[2].sessionID)
        var resumed = PowerHistory()
        resumed.record(reading(72), at: now)
        resumed.restore(restored, now: now)
        resumed.record(reading(72), at: now.addingTimeInterval(1))
        XCTAssertEqual(resumed.samples.map(\.chargePercent), [73, nil, 72, 72, 72])
        guard resumed.samples.count == 5 else { return }
        XCTAssertNotEqual(resumed.samples[2].sessionID, resumed.samples[3].sessionID)
        XCTAssertEqual(resumed.samples[3].sessionID, resumed.samples[4].sessionID)
    }

    func testLoadPrunesPastAndFutureEvenWhenClockLaterMovesBack() async throws {
        let directory = testDirectory()
        let store = PowerHistoryStore(directory: directory)
        var history = PowerHistory()
        for offset in [0.0, 10, 3600, 3610] {
            history.record(reading(72), at: start.addingTimeInterval(offset))
        }
        try await store.save(history.samples, revision: 1, now: start.addingTimeInterval(3610))
        let rolledBack = try await PowerHistoryStore(directory: directory).load(now: start.addingTimeInterval(3600))
        XCTAssertEqual(rolledBack.map(\.date), history.samples.prefix(3).map(\.date))
        let tomorrow = start.addingTimeInterval(86410)
        let kept = try await PowerHistoryStore(directory: directory).load(now: tomorrow)
        XCTAssertEqual(kept.map(\.date), [start.addingTimeInterval(10), start.addingTimeInterval(3600)])
        let reloaded = try await PowerHistoryStore(directory: directory).load(now: start.addingTimeInterval(3610))
        XCTAssertEqual(kept, reloaded)
        history.prune(now: tomorrow.addingTimeInterval(3601))
        XCTAssertTrue(history.samples.isEmpty)
        let final = try await store.load(now: tomorrow.addingTimeInterval(3601))
        XCTAssertTrue(final.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testOlderPeriodicCheckpointCannotOverwriteFinalFlush() async throws {
        let directory = testDirectory()
        let store = PowerHistoryStore(directory: directory)
        var history = PowerHistory()
        history.record(reading(64), at: start)
        let earlier = history.samples
        try await store.save(earlier, revision: 1, now: start)
        let now = start.addingTimeInterval(10)
        history.record(reading(63), at: now)
        try await store.save(history.samples, revision: 3, now: now)
        try await store.save(earlier, revision: 2, now: start)
        let kept = try await PowerHistoryStore(directory: directory).load(now: now)
        XCTAssertEqual(kept, history.samples)
        try await store.save(history.samples, revision: 4, now: now.addingTimeInterval(86401))
        let expired = try await PowerHistoryStore(directory: directory).load(now: now)
        XCTAssertTrue(expired.isEmpty)
    }

    func testCorruptHourDoesNotPreventGoodHoursOrLaterCheckpoints() async throws {
        let directory = testDirectory()
        let store = PowerHistoryStore(directory: directory)
        var history = PowerHistory()
        history.record(reading(75), at: start)
        let now = start.addingTimeInterval(3600)
        history.record(reading(73), at: now)
        try await store.save(history.samples, revision: 1, now: now)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let first = try XCTUnwrap(files.min { $0.lastPathComponent < $1.lastPathComponent })
        try Data("invalid".utf8).write(to: first)
        let next = PowerHistoryStore(directory: directory)
        var resumed = PowerHistory()
        let stored = try await next.load(now: now)
        XCTAssertEqual(stored.map(\.chargePercent), [73])
        resumed.restore(stored, now: now)
        let later = now.addingTimeInterval(3)
        resumed.record(reading(72), at: later)
        try await next.save(resumed.samples, revision: 1, now: later)
        let saved = try await PowerHistoryStore(directory: directory).load(now: later)
        XCTAssertEqual(saved, resumed.samples)
    }

    func testMissingMiddleHourSplitsHistoryButHealthyBoundariesStayContinuous() async throws {
        let directory = testDirectory()
        let store = PowerHistoryStore(directory: directory)
        var history = PowerHistory()
        for offset in stride(from: -10, through: 3610, by: 10) {
            history.record(reading(73), at: start.addingTimeInterval(Double(offset)))
        }
        let now = start.addingTimeInterval(3610)
        try await store.save(history.samples, revision: 1, now: now)
        var healthy = PowerHistory()
        healthy.restore(try await store.load(now: now), now: now)
        XCTAssertEqual(healthy.samples, history.samples)
        XCTAssertEqual(healthy.activities.count, 1)

        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "plist" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let middle = try XCTUnwrap(files.dropFirst().first)
        try FileManager.default.removeItem(at: middle)
        var restored = PowerHistory()
        restored.restore(try await store.load(now: now), now: now)
        XCTAssertEqual(restored.activities.map { $0.end.timeIntervalSince($0.start) }, [0, 10])
        let series = HistorySeries(samples: restored.samples, metric: .charge, minutes: 360, now: now)
        XCTAssertNil(series.point(at: start.addingTimeInterval(1800)))
        XCTAssertEqual(series.sourceDurations()?.adapter, 10)
    }

    func testEvictionOfAlreadyMissingFileDoesNotBlockLaterCheckpoints() async throws {
        let directory = testDirectory()
        let store = PowerHistoryStore(directory: directory)
        var history = PowerHistory()
        history.record(reading(65), at: start)
        try await store.save(history.samples, revision: 1, now: start)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(files.first { $0.pathExtension == "plist" })
        try FileManager.default.removeItem(at: file)
        let next = start.addingTimeInterval(86401)
        try await store.save([], revision: 2, now: next)
        history.record(reading(62), at: next)
        try await store.save(history.samples, revision: 3, now: next)
        let restored = try await PowerHistoryStore(directory: directory).load(now: next)
        XCTAssertEqual(restored, history.samples)
    }

    func testWriteFailureThrowsAndNextCheckpointCanRecover() async throws {
        let directory = testDirectory()
        let store = PowerHistoryStore(directory: directory)
        _ = try await store.load(now: start)
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
        var history = PowerHistory()
        history.record(reading(65), at: start)
        do {
            try await store.save(history.samples, revision: 1, now: start)
            XCTFail("The history path is a file, so a checkpoint should fail")
        } catch {
            XCTAssertTrue(error is CocoaError)
        }
        try FileManager.default.removeItem(at: directory)
        try await store.save(history.samples, revision: 2, now: start)
        let restored = try await PowerHistoryStore(directory: directory).load(now: start)
        XCTAssertEqual(restored, history.samples)
    }
}
