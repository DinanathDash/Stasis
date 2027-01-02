import XCTest
@testable import Stasis

@MainActor
final class PowerFlowTests: XCTestCase {
    func testRestingAndCharging() throws {
        let resting = try XCTUnwrap(PowerFlow(adapter: 20, battery: 0, ports: [], processor: 5))
        XCTAssertEqual(resting.inputs.map(\.endpoint), [.adapter])
        XCTAssertEqual(resting.outputs.map(\.endpoint), [.mac])
        XCTAssertEqual(resting.other, 15)
        let charging = try XCTUnwrap(PowerFlow(adapter: 60, battery: 35, ports: [6, 3], processor: 8))
        XCTAssertEqual(charging.outputs.map(\.endpoint), [.mac, .battery, .port(0), .port(1)])
        XCTAssertEqual(charging.outputs.map(\.watts), [16, 35, 6, 3])
        XCTAssertEqual(charging.other, 8)
    }

    func testBatteryAndHybridSupply() throws {
        let battery = try XCTUnwrap(PowerFlow(adapter: 0, battery: -18, ports: [], processor: nil))
        XCTAssertEqual(battery.inputs.map(\.endpoint), [.battery])
        XCTAssertEqual(battery.mac, 18)
        XCTAssertNil(battery.other)
        let hybrid = try XCTUnwrap(PowerFlow(adapter: 15, battery: -7, ports: [2], processor: 6))
        XCTAssertEqual(hybrid.inputs.map(\.watts), [15, 7])
        XCTAssertEqual(hybrid.mac, 20)
        XCTAssertEqual(hybrid.other, 14)
    }

    func testAggregateExportsCountedOnce() throws {
        let flow = try XCTUnwrap(PowerFlow(adapter: 30, battery: 0, ports: [4, 3, 5], processor: 25))
        XCTAssertEqual(flow.outputs.map(\.watts), [18, 12])
        XCTAssertNil(flow.processor)
        XCTAssertNil(flow.other)
    }

    func testInconsistentOrMissingSamples() {
        XCTAssertNil(PowerFlow(adapter: 0, battery: 0, ports: [], processor: nil))
        XCTAssertNil(PowerFlow(adapter: 1, battery: 4, ports: [], processor: nil))
        XCTAssertNil(PowerFlow(adapter: 12, battery: 4, ports: [9], processor: nil))
        XCTAssertNil(PowerFlow(adapter: .nan, battery: 0, ports: [], processor: nil))
        XCTAssertNil(PowerFlow(adapter: 10, battery: 0, ports: [], processor: 0)?.processor)
    }

    func testMixedInputsKeepTheirRatioAndSpacingAtMac() {
        let bands = PowerFlow.bands(watts: [8, 30], height: 144, gap: 20)
        XCTAssertEqual(bands[0].height / bands[1].height, 8.0 / 30.0, accuracy: 0.001)
        XCTAssertEqual(bands[1].packedY - bands[1].height / 2
                       - (bands[0].packedY + bands[0].height / 2), 3, accuracy: 0.001)
        let group = PowerFlow.Band.group(bands)
        XCTAssertEqual(group.midY, 72, accuracy: 0.001)
        XCTAssertEqual(group.height, 127, accuracy: 0.001)
    }

    func testChargingAndMacInletStaySeparatedWithTwoPorts() {
        let height = PowerFlow.diagramHeight(rows: 5, minimum: 144)
        let bands = PowerFlow.bands(watts: [35, 8, 8, 6, 3], height: height, gap: 5)
        let mac = PowerFlow.Band.group(Array(bands[1...2]))
        let inlets = [bands[0], mac, bands[3], bands[4]]
        for (upper, lower) in zip(inlets, inlets.dropFirst()) {
            let halfHeights = (upper.height + lower.height) / 2
            XCTAssertGreaterThanOrEqual(lower.packedY - upper.packedY - halfHeights, 3)
            XCTAssertGreaterThanOrEqual(lower.midY - upper.midY - halfHeights, 3)
        }
        XCTAssertGreaterThan(bands[0].height, mac.height)
        XCTAssertEqual(bands[4].midY + bands[4].height / 2, height, accuracy: 0.001)
    }

    func testSmallOutputsKeepIconPadding() {
        for rows in 2...5 {
            let height = PowerFlow.diagramHeight(rows: rows, minimum: 121)
            let watts = [100.0] + Array(repeating: 1.0, count: rows - 1)
            let bands = PowerFlow.bands(watts: watts, height: height, gap: rows > 3 ? 5 : 10)
            XCTAssertTrue(bands.allSatisfy { $0.height >= 26 })
        }
    }
}
