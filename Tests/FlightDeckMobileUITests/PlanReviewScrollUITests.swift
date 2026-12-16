import XCTest

/// A plan whose blocks take comments still scrolls.
///
/// Each block watches for a touch so it can highlight under the finger, and the gesture it used
/// for that claimed every touch from the moment it landed: the plan did not move at all, at any
/// speed. Only the `annotate` tier has the taps, so a read-only plan scrolled and hid it.
///
/// Drives `UITestHarness.planReview`, the real screen over a plan several screens long.
final class PlanReviewScrollUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["-UITestHarness", "planReview"]
        app.launch()
        XCTAssertTrue(paragraph(1).waitForExistence(timeout: 30), "the plan never drew")
    }

    private func paragraph(_ n: Int) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Paragraph \(n) ")).firstMatch
    }

    private func assertADragScrolls(_ velocity: XCUIGestureVelocity, line: UInt = #line) {
        let before = paragraph(1).frame.minY
        let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let high = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        low.press(forDuration: 0.02, thenDragTo: high, withVelocity: velocity, thenHoldForDuration: 0.3)
        XCTAssertTrue(!paragraph(1).exists || paragraph(1).frame.minY < before - 30,
                      "a drag over the plan's blocks did not scroll it", line: line)
        XCTAssertFalse(app.navigationBars["Comment"].exists, "the drag opened a comment", line: line)
    }

    func testASlowDragScrollsThePlan() { assertADragScrolls(200) }
    func testAFastDragScrollsThePlan() { assertADragScrolls(2_000) }

    /// What the gesture is there beside, and must keep working.
    func testATapOnABlockStillOpensItsComment() {
        paragraph(1).tap()
        XCTAssertTrue(app.navigationBars["Comment"].waitForExistence(timeout: 5))
    }
}
