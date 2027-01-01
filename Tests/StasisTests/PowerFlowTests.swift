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
}
