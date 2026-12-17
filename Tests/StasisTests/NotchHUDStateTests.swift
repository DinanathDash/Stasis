import XCTest
@testable import Stasis

@MainActor
final class NotchHUDStateTests: XCTestCase {
    func testWidthsZeroWhenHidden() {
        let state = NotchHUDState()
        state.statusText = "Charging"
        state.isVisible = false

        XCTAssertEqual(state.leftContentWidth, 0)
        XCTAssertEqual(state.rightContentWidth, 0)
        XCTAssertEqual(state.correctionOffset, 0)
    }

    func testCachedTextWidthUpdatesWhenStatusTextChanges() {
        let state = NotchHUDState()
        state.isVisible = true
        state.statusText = "On"
        let shortWidth = state.leftContentWidth

        // Repeated read returns same cached width
        XCTAssertEqual(state.leftContentWidth, shortWidth)

        state.statusText = "Calibrating (Charging up)"
        let longWidth = state.leftContentWidth

        XCTAssertGreaterThan(longWidth, shortWidth)
        XCTAssertEqual(
            state.correctionOffset,
            (state.rightContentWidth - longWidth) / 2,
            accuracy: 0.001
        )
    }
}
