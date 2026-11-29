import XCTest

/// The wave map pages sideways and the header follows (`ReviewWaveMapView`), now that its pager
/// builds only the pages near the one shown. On `TaskViewPerfHarness`'s 14-wave plan.
final class TaskViewMapPagingUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testSwipingTurnsTheWaveAndBack() {
        let app = XCUIApplication()
        app.launchArguments += ["-UITestHarness", "taskViewPerf", "-TaskView", "Map"]
        app.launch()
        let first = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Wave 1 of 14'")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 20))
        add(XCTAttachment(screenshot: app.screenshot()))

        // A swipe across a task row, the map's own row of the list.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.8))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.8))
        start.press(forDuration: 0.05, thenDragTo: end)
        let second = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Wave 2 of 14'")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 5), "a swipe turns to wave 2")
        add(XCTAttachment(screenshot: app.screenshot()))

        for _ in 0..<3 { start.press(forDuration: 0.05, thenDragTo: end) }
        let fifth = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Wave 5 of 14'")).firstMatch
        XCTAssertTrue(fifth.waitForExistence(timeout: 5), "pages further out are built as they come in")
        add(XCTAttachment(screenshot: app.screenshot()))

        end.press(forDuration: 0.05, thenDragTo: start)
        let fourth = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Wave 4 of 14'")).firstMatch
        XCTAssertTrue(fourth.waitForExistence(timeout: 5), "and back")
    }
}
