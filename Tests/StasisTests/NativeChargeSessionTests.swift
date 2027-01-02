import XCTest
import smc_power

final class NativeChargeSessionTests: XCTestCase {
    private final class Backend: NativeChargeBackend {
        let limits = [80, 85, 90, 95, 100]
        var current = 80
        var writes = [Int]()
        var reject = false
        var ignore = false

        func readLimit() throws -> Int { current }
        func writeLimit(_ value: Int) throws {
            writes.append(value)
            if reject { throw NativeChargeError.unavailable }
            if !ignore { current = value }
        }
    }

    private let backend = Backend()
    private let suite = UUID().uuidString
    private func session() throws -> NativeChargeSession {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return NativeChargeSession(backend: backend, defaults: defaults)
    }

    override func tearDown() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testUnmanagedStartupAndNoOpDoNotClaimLimit() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(100, forKey: "nativeChargeOriginalLimit")
        try session().restore()
        try session().apply(80)
        backend.current = 90
        try session().restore()
        XCTAssertEqual(backend.writes, [])
    }

    func testManagedRestartTopUpAndRepeatedDisconnect() throws {
        try session().apply(85)
        try session().apply(85)
        try session().apply(100)
        try session().restore()
        try session().restore()
        XCTAssertEqual(backend.writes, [85, 100, 80])
    }

    func testManualChangeWinsOnRelease() throws {
        try session().apply(95)
        backend.current = 85
        try session().restore()
        backend.current = 95
        try session().restore()
        XCTAssertEqual(backend.writes, [95])
    }

    func testRejectedWriteNeverOwnsLaterManualValue() throws {
        backend.reject = true
        XCTAssertThrowsError(try session().apply(90))
        backend.current = 90
        try session().restore()
        XCTAssertEqual(backend.writes, [90])
    }

    func testRestoreCanRetryAfterFailure() throws {
        try session().apply(95)
        backend.reject = true
        XCTAssertThrowsError(try session().restore())
        backend.reject = false
        try session().restore()
        XCTAssertEqual(backend.current, 80)
    }

    func testUnchangedReadbackPreservesEarlierOwnership() throws {
        try session().apply(85)
        backend.ignore = true
        XCTAssertThrowsError(try session().apply(95))
        backend.ignore = false
        try session().restore()
        XCTAssertEqual(backend.writes, [85, 95, 80])
    }

    func testReadbackMismatchIsReported() throws {
        backend.ignore = true
        XCTAssertThrowsError(try session().apply(90))
        backend.current = 90
        try session().restore()
        XCTAssertEqual(backend.writes, [90])
    }
}
