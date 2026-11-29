import XCTest

/// Scrolls the released plan's task view (`TaskViewPerfHarness`, 101 tasks) and reports what it
/// costs: hitch time per second of scrolling (a device only), and the app's CPU. A measurement,
/// not a gate — it sets no baseline. Run it on a device in Release; a simulator's numbers say
/// little about a phone's frames, though its CPU compares builds fairly.
///
/// Inside `measure` nothing queries an element. A query snapshots the app's accessibility tree,
/// and that work lands in the app's CPU: `waitForExistence` polling it was most of what an
/// "idle" screen appeared to spend. The swipes drag from fixed points of the window instead.
final class TaskViewScrollPerfTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testScrollTheMap() { scroll(view: "Map") }
    func testScrollTheList() { scroll(view: "List") }
    /// Sitting still on the screen: what the app spends with nobody touching it.
    func testIdleOnTheList() { idle(view: "List") }
    func testIdleOnTheMap() { idle(view: "Map") }

    private func launch(_ view: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-UITestHarness", "taskViewPerf", "-TaskView", view]
        app.launch()
        XCTAssertTrue(app.collectionViews.firstMatch.waitForExistence(timeout: 20))
        // Let the first layout and the first detail read land before anything is timed.
        Thread.sleep(forTimeInterval: 2)
        return app
    }

    private func scroll(view: String) {
        let app = launch(view)
        let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        let high = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: [XCTOSSignpostMetric.scrollDraggingMetric, XCTOSSignpostMetric.scrollDecelerationMetric,
                          XCTCPUMetric(application: app)], options: options) {
            for _ in 0..<3 { low.press(forDuration: 0.01, thenDragTo: high, withVelocity: .fast, thenHoldForDuration: 0) }
            Thread.sleep(forTimeInterval: 1.5)
            for _ in 0..<3 { high.press(forDuration: 0.01, thenDragTo: low, withVelocity: .fast, thenHoldForDuration: 0) }
            Thread.sleep(forTimeInterval: 1.5)
        }
    }

    private func idle(view: String) {
        let app = launch(view)
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTCPUMetric(application: app)], options: options) {
            Thread.sleep(forTimeInterval: 10)
        }
    }
}
