import XCTest

/// Reading back through a long conversation with a real finger: what is loaded while it is down,
/// and what happens once it lifts. `ScrollbackAnchor` turns on that difference, and only real
/// touches make it. `ScrollbackPagingTests` covers the rest without them.
///
/// Drives `UITestHarness.scrollback`: 2,000 messages, one page per round trip. History waits for
/// the first drag (or Go), and Top puts the list at the start of what is loaded.
final class ScrollbackUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["-UITestHarness", "scrollback"]
        app.launch()
        XCTAssertTrue(message(1_999).waitForExistence(timeout: 30), "the newest page never landed")
        app.buttons["Top"].tap()
        XCTAssertTrue(message(1_961).waitForExistence(timeout: 10), "the list never reached its top")
    }

    private func message(_ row: Int) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Row \(row).")).firstMatch
    }

    private var pagesRead: Int { Int(app.staticTexts["scrollback-pages"].label) ?? -1 }

    private func wait(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// A drag down the screen, which is towards older messages.
    private func drag(_ velocity: XCUIGestureVelocity, thenHold seconds: TimeInterval) {
        let high = app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.25))
        let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.75))
        high.press(forDuration: 0.01, thenDragTo: low, withVelocity: velocity, thenHoldForDuration: seconds)
    }

    /// Holding the list down at its top is how a reader travels a long way back, so pages keep
    /// coming for as long as they do. Letting go ends it.
    func testAFingerHeldAtTheTopKeepsReadingUntilItLifts() {
        drag(1_500, thenHold: 3)
        // Past the pause before a run's last page.
        wait(3)
        let read = pagesRead
        XCTAssertGreaterThanOrEqual(read, 6, "history stopped arriving under a held finger")
        wait(2)
        XCTAssertEqual(pagesRead, read, "history kept arriving after the finger lifted")
    }

    /// A fling that runs into the top gets a few pages above it, and whatever momentum it had
    /// left carries on into them. It used to read the transcript to its first line.
    func testAFlingIntoTheTopReadsARunOrTwoAndStops() {
        drag(3_000, thenHold: 0)
        wait(3)
        let read = pagesRead
        // One run for reaching the top, and one more if the fling carried on past its trigger.
        XCTAssertLessThanOrEqual(read, 6, "pages kept landing with no finger on the screen")
        wait(2)
        XCTAssertEqual(pagesRead, read, "pages kept landing with the list at rest")
    }
}
