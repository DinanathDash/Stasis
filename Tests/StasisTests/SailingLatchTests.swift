import XCTest
@testable import smc_power

final class SailingLatchTests: XCTestCase {
    func testChargesAllTheWayToLimitBeforePausingInsideBand() {
        var latch = SailingLatch()
        let limit: UInt8 = 80
        let threshold: UInt8 = 65

        // Plugged in below threshold: charge up through the threshold to the limit.
        XCTAssertFalse(latch.shouldPause(percent: 50, limit: limit, threshold: threshold, active: true))
        XCTAssertFalse(latch.shouldPause(percent: 65, limit: limit, threshold: threshold, active: true))
        XCTAssertFalse(latch.shouldPause(percent: 72, limit: limit, threshold: threshold, active: true))
        XCTAssertFalse(latch.shouldPause(percent: 79, limit: limit, threshold: threshold, active: true))
        XCTAssertFalse(latch.hasReachedLimit)

        // Reaching limit arms the latch.
        XCTAssertFalse(latch.shouldPause(percent: 80, limit: limit, threshold: threshold, active: true))
        XCTAssertTrue(latch.hasReachedLimit)

        // Natural drift inside [threshold, limit) stays paused.
        XCTAssertTrue(latch.shouldPause(percent: 79, limit: limit, threshold: threshold, active: true))
        XCTAssertTrue(latch.shouldPause(percent: 72, limit: limit, threshold: threshold, active: true))
        XCTAssertTrue(latch.shouldPause(percent: 65, limit: limit, threshold: threshold, active: true))

        // Dropping below threshold clears the latch so it charges all the way back to limit.
        XCTAssertFalse(latch.shouldPause(percent: 64, limit: limit, threshold: threshold, active: true))
        XCTAssertFalse(latch.hasReachedLimit)
        XCTAssertFalse(latch.shouldPause(percent: 65, limit: limit, threshold: threshold, active: true))
        XCTAssertFalse(latch.shouldPause(percent: 78, limit: limit, threshold: threshold, active: true))
    }

    func testPluggingInInsideBandChargesToLimitFirst() {
        var latch = SailingLatch()

        XCTAssertFalse(latch.shouldPause(percent: 72, limit: 80, threshold: 65, active: true))
        XCTAssertFalse(latch.hasReachedLimit)
    }

    func testResetClearsLatchForNextPlugInSession() {
        var latch = SailingLatch()

        _ = latch.shouldPause(percent: 80, limit: 80, threshold: 65, active: true)
        XCTAssertTrue(latch.hasReachedLimit)

        latch.reset()
        XCTAssertFalse(latch.hasReachedLimit)
        XCTAssertFalse(latch.shouldPause(percent: 75, limit: 80, threshold: 65, active: true))
    }

    func testRaisingChargeLimitClearsLatchEvenWhenInsideNewBand() {
        var latch = SailingLatch()

        _ = latch.shouldPause(percent: 80, limit: 80, threshold: 65, active: true)
        XCTAssertTrue(latch.shouldPause(percent: 78, limit: 80, threshold: 65, active: true))

        // Raising limit to 90% (threshold 75%) leaves 78% inside the new band,
        // so the latch must clear and allow charging up to 90%.
        XCTAssertFalse(latch.shouldPause(percent: 78, limit: 90, threshold: 75, active: true))
        XCTAssertFalse(latch.hasReachedLimit)
    }

    func testLoweringChargeLimitPreservesLatchInsideNewBand() {
        var latch = SailingLatch()

        _ = latch.shouldPause(percent: 90, limit: 90, threshold: 75, active: true)
        XCTAssertTrue(latch.shouldPause(percent: 82, limit: 90, threshold: 75, active: true))

        // Lowering limit to 85% (threshold 70%) keeps 82% sailing down to 70%.
        XCTAssertTrue(latch.shouldPause(percent: 82, limit: 85, threshold: 70, active: true))
    }

    func testInactiveOrNilThresholdClearsLatch() {
        var latch = SailingLatch()

        _ = latch.shouldPause(percent: 80, limit: 80, threshold: 65, active: true)
        XCTAssertTrue(latch.hasReachedLimit)

        // Override mode (e.g. .toLimit / .toFull) or sailing disabled
        XCTAssertFalse(latch.shouldPause(percent: 75, limit: 80, threshold: 65, active: false))
        XCTAssertFalse(latch.hasReachedLimit)

        _ = latch.shouldPause(percent: 90, limit: 90, threshold: 80, active: true)
        XCTAssertTrue(latch.hasReachedLimit)

        // Nil threshold (e.g. PowerUI limit dropped to 80)
        XCTAssertFalse(latch.shouldPause(percent: 79, limit: 80, threshold: nil, active: true))
        XCTAssertFalse(latch.hasReachedLimit)
    }
}
