import ServiceManagement
import XCTest
@testable import Stasis

@MainActor
final class LaunchAtLoginServiceTests: XCTestCase {
    @MainActor
    private final class Item {
        var status: SMAppService.Status = .notRegistered
        var saved: Bool?
        var requests: [Bool] = []
        var result: SMAppService.Status?
        var fails = false

        func request(_ enabled: Bool) throws {
            requests.append(enabled)
            if let result {
                status = result
            } else if !fails {
                status = enabled ? .enabled : .notRegistered
            }
            if fails { throw CocoaError(.fileWriteNoPermission) }
        }

        func service() -> LaunchAtLoginService {
            LaunchAtLoginService(
                readStatus: { self.status },
                register: { try self.request(true) },
                unregister: { try self.request(false) },
                saveEnabled: { self.saved = $0 }
            )
        }
    }

    func testMissingOptedInItemIsRecoveredOnce() {
        let item = Item()
        let service = item.service()
        service.reconcileAtLaunch(wasEnabled: true)
        service.reconcileAtLaunch(wasEnabled: true)
        XCTAssertEqual(item.requests, [true])
        XCTAssertTrue(service.isEnabled)
        XCTAssertEqual(item.saved, true)
    }

    func testLookupFailurePreservesSavedOptInForRecovery() {
        let item = Item()
        item.saved = true
        item.status = .notFound
        let service = item.service()
        service.reconcileAtLaunch(wasEnabled: true)
        service.refresh()
        XCTAssertTrue(item.requests.isEmpty)
        XCTAssertFalse(service.isEnabled)
        XCTAssertEqual(item.saved, true)
        item.status = .notRegistered
        service.reconcileAtLaunch(wasEnabled: item.saved == true)
        XCTAssertEqual(item.requests, [true])
        XCTAssertTrue(service.isEnabled)
    }

    func testResetClearsSavedOptInEvenIfLookupFails() {
        let item = Item()
        item.saved = true
        item.status = .notFound
        let service = item.service()
        service.setLaunchAtLogin(false)
        XCTAssertEqual(item.saved, false)
        XCTAssertTrue(item.requests.isEmpty)
    }

    func testLaunchRespectsExistingSystemState() {
        let item = Item()
        let service = item.service()
        service.reconcileAtLaunch(wasEnabled: false)
        XCTAssertEqual(item.saved, false)
        item.status = .enabled
        service.reconcileAtLaunch(wasEnabled: false)
        XCTAssertEqual(item.saved, true)
        item.status = .notFound
        service.reconcileAtLaunch(wasEnabled: true)
        XCTAssertFalse(service.isEnabled)
        XCTAssertTrue(item.requests.isEmpty)
    }

    func testApprovalIsNotReportedAsEnabledOrRetried() {
        let item = Item()
        item.result = .requiresApproval
        let service = item.service()
        service.setLaunchAtLogin(true)
        service.reconcileAtLaunch(wasEnabled: true)
        service.setLaunchAtLogin(true)
        XCTAssertEqual(item.requests, [true])
        XCTAssertEqual(service.status, .requiresApproval)
        XCTAssertFalse(service.isEnabled)
        XCTAssertEqual(item.saved, false)
        item.status = .enabled
        service.refresh()
        XCTAssertTrue(service.isEnabled)
        XCTAssertEqual(item.saved, true)
        item.status = .notRegistered
        service.refresh()
        XCTAssertEqual(item.saved, false)
        XCTAssertEqual(item.requests, [true])
    }

    func testRegistrationFailureRollsBackAndCanBeRetried() {
        let item = Item()
        item.fails = true
        let service = item.service()
        service.setLaunchAtLogin(true)
        XCTAssertFalse(service.isEnabled)
        XCTAssertEqual(item.saved, false)
        XCTAssertNotNil(service.errorMessage)
        item.fails = false
        service.setLaunchAtLogin(true)
        XCTAssertTrue(service.isEnabled)
        XCTAssertNil(service.errorMessage)
    }

    func testFailedUnregistrationKeepsEnabledState() {
        let item = Item()
        item.status = .enabled
        item.fails = true
        let service = item.service()
        service.setLaunchAtLogin(false)
        XCTAssertTrue(service.isEnabled)
        XCTAssertEqual(item.saved, true)
        XCTAssertNotNil(service.errorMessage)
    }

    func testStatusWinsWhenRegisterThrowsAfterTakingEffect() {
        let item = Item()
        item.result = .enabled
        item.fails = true
        let service = item.service()
        service.setLaunchAtLogin(true)
        XCTAssertTrue(service.isEnabled)
        XCTAssertEqual(item.saved, true)
        XCTAssertNil(service.errorMessage)
    }

    func testUnchangedStatusIsReportedEvenWhenRegisterDoesNotThrow() {
        let item = Item()
        item.result = .notRegistered
        let service = item.service()
        service.setLaunchAtLogin(true)
        XCTAssertNotNil(service.errorMessage)
        XCTAssertEqual(item.saved, false)
    }

    func testResetCanUnregisterAnItemAwaitingApproval() {
        let item = Item()
        item.status = .requiresApproval
        let service = item.service()
        service.setLaunchAtLogin(false)
        service.setLaunchAtLogin(false)
        XCTAssertEqual(item.requests, [false])
        XCTAssertEqual(service.status, .notRegistered)
        XCTAssertEqual(item.saved, false)
    }
}
