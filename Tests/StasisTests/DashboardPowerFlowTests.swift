import XCTest
@testable import Stasis

@MainActor
final class DashboardPowerFlowTests: XCTestCase {
    func testRestingAndCharging() throws {
        let resting = try XCTUnwrap(DashboardPowerFlow(adapter: 20, battery: 0, ports: []))
        XCTAssertEqual(resting.inputs.map(\.endpoint), [.adapter])
        XCTAssertEqual(resting.outputs.map(\.endpoint), [.mac])
        XCTAssertEqual(resting.mac, 20)
        let charging = try XCTUnwrap(DashboardPowerFlow(adapter: 60, battery: 35, ports: [6, 3]))
        XCTAssertEqual(charging.outputs.map(\.endpoint), [.mac, .battery, .port(0), .port(1)])
        XCTAssertEqual(charging.outputs.map(\.watts), [16, 35, 6, 3])
    }

    func testBatteryAndHybridSupply() throws {
        let battery = try XCTUnwrap(DashboardPowerFlow(adapter: 0, battery: -18, ports: []))
        XCTAssertEqual(battery.inputs.map(\.endpoint), [.battery])
        XCTAssertEqual(battery.mac, 18)
        let hybrid = try XCTUnwrap(DashboardPowerFlow(adapter: 15, battery: -7, ports: [2]))
        XCTAssertEqual(hybrid.inputs.map(\.watts), [15, 7])
        XCTAssertEqual(hybrid.mac, 20)
    }

    func testAggregateExportsCountedOnce() throws {
        let flow = try XCTUnwrap(DashboardPowerFlow(adapter: 30, battery: 0, ports: [4, 3, 5]))
        XCTAssertEqual(flow.outputs.map(\.watts), [18, 12])
    }

    func testInconsistentOrMissingSamples() {
        XCTAssertNil(DashboardPowerFlow(adapter: 0, battery: 0, ports: []))
        XCTAssertNil(DashboardPowerFlow(adapter: 1, battery: 4, ports: []))
        XCTAssertNil(DashboardPowerFlow(adapter: 12, battery: 4, ports: [9]))
        XCTAssertNil(DashboardPowerFlow(adapter: .nan, battery: 0, ports: []))
    }

    func testMixedInputsKeepTheirRatioAndSpacingAtMac() {
        let bands = DashboardPowerFlow.bands(watts: [8, 30], height: 144, gap: 20)
        XCTAssertEqual(bands[0].height / bands[1].height, 8.0 / 30.0, accuracy: 0.001)
        XCTAssertEqual(bands[1].packedY - bands[1].height / 2
                       - (bands[0].packedY + bands[0].height / 2), 3, accuracy: 0.001)
        let group = DashboardPowerFlow.Band.group(bands)
        XCTAssertEqual(group.midY, 72, accuracy: 0.001)
        XCTAssertEqual(group.height, 127, accuracy: 0.001)
    }

    func testBatteryAndMacBandsStaySeparatedWithTwoPorts() {
        let height = DashboardPowerFlow.diagramHeight(rows: 4, minimum: 164)
        let bands = DashboardPowerFlow.bands(watts: [35, 16, 6, 3], height: height, gap: 5)
        for (upper, lower) in zip(bands, bands.dropFirst()) {
            let halfHeights = (upper.height + lower.height) / 2
            XCTAssertGreaterThanOrEqual(lower.packedY - upper.packedY - halfHeights, 3)
            XCTAssertGreaterThanOrEqual(lower.midY - upper.midY - halfHeights, 3)
        }
        XCTAssertGreaterThan(bands[0].height, bands[1].height)
        XCTAssertEqual(bands[3].midY + bands[3].height / 2, height, accuracy: 0.001)
    }

    func testSmallOutputsKeepIconPadding() {
        for rows in 2...4 {
            let height = DashboardPowerFlow.diagramHeight(rows: rows, minimum: 121)
            let watts = [100.0] + Array(repeating: 1.0, count: rows - 1)
            let bands = DashboardPowerFlow.bands(watts: watts, height: height, gap: rows > 3 ? 5 : 10)
            XCTAssertTrue(bands.allSatisfy { $0.height >= 26 })
        }
    }
}
