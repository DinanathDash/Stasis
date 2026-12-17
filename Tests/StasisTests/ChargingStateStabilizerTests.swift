import XCTest
@testable import Stasis

final class ChargingStateStabilizerTests: XCTestCase {
    func testSailingModeJitterWithinDeadbandNeverTriggersCharging() {
        var stabilizer = ChargingStateStabilizer()

        XCTAssertFalse(stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: false).isCharging)

        let jitterSamples = [0.0, 0.06, -0.18, 0.0588, 0.45, -0.5, 0.8]
        for power in jitterSamples {
            let result = stabilizer.updateFromSMC(
                externalConnected: true,
                batteryPower: power,
                ioKitIsCharging: false
            )
            XCTAssertFalse(result.isCharging, "Expected not charging for power=\(power)W")
            XCTAssertFalse(result.needsFollowUpPoll)
        }
    }

    func testSinglePositiveSpikeDoesNotFlipChargingWhenFollowingSampleSettles() {
        var stabilizer = ChargingStateStabilizer()

        XCTAssertFalse(stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: false).isCharging)

        let first = stabilizer.updateFromSMC(
            externalConnected: true,
            batteryPower: 1.5,
            ioKitIsCharging: false
        )
        XCTAssertFalse(first.isCharging)
        XCTAssertTrue(first.needsFollowUpPoll)

        let second = stabilizer.updateFromSMC(
            externalConnected: true,
            batteryPower: 0.05,
            ioKitIsCharging: false
        )
        XCTAssertFalse(second.isCharging)
        XCTAssertFalse(second.needsFollowUpPoll)
    }

    func testConfirmedChargingStartWhenIOKitLags() {
        var stabilizer = ChargingStateStabilizer()

        XCTAssertFalse(stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: false).isCharging)

        let first = stabilizer.updateFromSMC(
            externalConnected: true,
            batteryPower: 18.0,
            ioKitIsCharging: false
        )
        XCTAssertFalse(first.isCharging)
        XCTAssertTrue(first.needsFollowUpPoll)

        let second = stabilizer.updateFromSMC(
            externalConnected: true,
            batteryPower: 20.0,
            ioKitIsCharging: false
        )
        XCTAssertTrue(second.isCharging)
        XCTAssertFalse(second.needsFollowUpPoll)
    }

    func testStopChargingSettlingNearZeroClearsIsChargingPromptly() {
        var stabilizer = ChargingStateStabilizer()

        XCTAssertTrue(stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: true).isCharging)
        XCTAssertTrue(
            stabilizer.updateFromSMC(
                externalConnected: true,
                batteryPower: 22.0,
                ioKitIsCharging: true
            ).isCharging
        )

        // IOKit reports charging stopped while SMC sample is still stale (+22W): refresh SMC immediately.
        let iokitStop = stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: false)
        XCTAssertTrue(iokitStop.isCharging)
        XCTAssertTrue(iokitStop.shouldPollSMC)

        // Fresh SMC reading settles near 0W without crossing -0.8W: must clear isCharging.
        let smcZero = stabilizer.updateFromSMC(
            externalConnected: true,
            batteryPower: 0.02,
            ioKitIsCharging: false
        )
        XCTAssertFalse(smcZero.isCharging)
        XCTAssertFalse(smcZero.needsFollowUpPoll)
    }

    func testStopChargingWithCurrentSMCAlreadyNearZeroClearsImmediatelyOnIOKit() {
        var stabilizer = ChargingStateStabilizer()

        _ = stabilizer.updateFromSMC(
            externalConnected: true,
            batteryPower: 0.4,
            ioKitIsCharging: true
        )
        XCTAssertTrue(stabilizer.isCharging)

        let result = stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: false)
        XCTAssertFalse(result.isCharging)
        XCTAssertFalse(result.shouldPollSMC)
    }

    func testBriefNegativeTransientWhileChargingDoesNotFlipState() {
        var stabilizer = ChargingStateStabilizer()

        _ = stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: true)
        _ = stabilizer.updateFromSMC(externalConnected: true, batteryPower: 12.0, ioKitIsCharging: true)

        let dip = stabilizer.updateFromSMC(
            externalConnected: true,
            batteryPower: -1.5,
            ioKitIsCharging: true
        )
        XCTAssertTrue(dip.isCharging)
        XCTAssertTrue(dip.needsFollowUpPoll)

        let recovery = stabilizer.updateFromSMC(
            externalConnected: true,
            batteryPower: 5.0,
            ioKitIsCharging: true
        )
        XCTAssertTrue(recovery.isCharging)
        XCTAssertFalse(recovery.needsFollowUpPoll)
    }

    func testConfirmedDischargeWhilePluggedInDoesNotBounceBackOnStaleIOKit() {
        var stabilizer = ChargingStateStabilizer()

        _ = stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: true)
        _ = stabilizer.updateFromSMC(externalConnected: true, batteryPower: 15.0, ioKitIsCharging: true)

        let first = stabilizer.updateFromSMC(
            externalConnected: true,
            batteryPower: -2.0,
            ioKitIsCharging: true
        )
        XCTAssertTrue(first.isCharging)
        XCTAssertTrue(first.needsFollowUpPoll)

        let second = stabilizer.updateFromSMC(
            externalConnected: true,
            batteryPower: -2.5,
            ioKitIsCharging: true
        )
        XCTAssertFalse(second.isCharging)
        XCTAssertFalse(second.needsFollowUpPoll)

        // Subsequent non-rising IOKit tick (still lagging true) must not revert to charging.
        let staleIOKit = stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: true)
        XCTAssertFalse(staleIOKit.isCharging)
    }

    func testIOKitRisingEdgeTriggersChargingAndSMCVerification() {
        var stabilizer = ChargingStateStabilizer()

        _ = stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: false)
        _ = stabilizer.updateFromSMC(externalConnected: true, batteryPower: -0.18, ioKitIsCharging: false)
        XCTAssertFalse(stabilizer.isCharging)

        let rising = stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: true)
        XCTAssertTrue(rising.isCharging)
        XCTAssertTrue(rising.shouldPollSMC)
    }

    func testDisconnectResetsStateForNextPlugIn() {
        var stabilizer = ChargingStateStabilizer()

        _ = stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: true)
        _ = stabilizer.updateFromSMC(externalConnected: true, batteryPower: 20.0, ioKitIsCharging: true)
        XCTAssertTrue(stabilizer.isCharging)

        let disconnected = stabilizer.updateFromIOKit(externalConnected: false, ioKitIsCharging: false)
        XCTAssertFalse(disconnected.isCharging)

        let reconnected = stabilizer.updateFromIOKit(externalConnected: true, ioKitIsCharging: false)
        XCTAssertFalse(reconnected.isCharging)
    }
}
