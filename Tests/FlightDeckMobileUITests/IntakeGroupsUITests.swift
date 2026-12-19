import XCTest

/// The Sessions list's intake groups on the real `FleetListScreen`, over the `intakeGroups`
/// harness's cached fixture fleet: the leading chevron closes and opens a group without pushing,
/// and the rest of the row still pushes the intake screen.
final class IntakeGroupsUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    /// A list row's label is its contents combined, so rows are found by what their label contains.
    private func row(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// Kept on success too: these are the pictures a design review reads.
    private func keep(_ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// A closed project is one line: what it needs, with no swarm card under it.
    func testAClosedProjectIsOneLine() {
        let app = XCUIApplication()
        app.launchArguments += ["-UITestHarness", "intakeGroups"]
        app.launch()
        XCTAssertTrue(app.buttons["Expand larkos"].waitForExistence(timeout: 20))
        keep(app)
        XCTAssertEqual(app.buttons["Expand larkos"].value as? String,
                       "3 sessions, 1 session waiting for you, 1 plan needs you, 1 working, 1 unread")
        XCTAssertEqual(app.buttons["Expand harbor"].value as? String, "2 sessions, 1 working")
        XCTAssertEqual(app.buttons["Expand pelican"].value as? String, "2 sessions")
        XCTAssertFalse(app.staticTexts["swarm-card-title"].exists, "closing a project must not put its swarm cards back")
        XCTAssertLessThan(app.buttons["Expand harbor"].frame.minY - app.buttons["Expand larkos"].frame.minY, 80)

        app.buttons["Expand larkos"].press(forDuration: 1)
        XCTAssertTrue(app.buttons["Pause Ready tasks"].firstMatch.waitForExistence(timeout: 5), "its swarms can still be paused")
        keep(app)
    }

    func testChevronTogglesTheGroupAndTheRowStillPushes() {
        let app = XCUIApplication()
        app.launchArguments += ["-UITestHarness", "intakeGroups"]
        app.launch()

        // The blocked intake sorts first (it needs you); its agents sit under it.
        let child = row(app, "fc-locks-hooks")
        XCTAssertTrue(child.waitForExistence(timeout: 20), "a swarm agent is listed under its intake")
        add(XCTAttachment(screenshot: app.screenshot()))
        // An intake's swarm is its row's one control, not a card of its own.
        XCTAssertTrue(app.buttons["intake-swarm-control"].exists, "the intake row carries its swarm's pause")
        XCTAssertFalse(app.staticTexts["swarm-card-title"].exists, "no swarm card under an intake that has a row")

        app.buttons["Collapse FC parallel intakes, phase 2"].tap()
        XCTAssertTrue(app.buttons["Expand FC parallel intakes, phase 2"].waitForExistence(timeout: 5))
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: child)
        wait(for: [gone], timeout: 5)
        XCTAssertTrue(row(app, "4 sessions hidden").exists, "the closed row says what it hides")
        XCTAssertFalse(app.navigationBars.buttons["Sessions"].exists, "the chevron does not push")
        add(XCTAttachment(screenshot: app.screenshot()))

        app.buttons["Expand FC parallel intakes, phase 2"].tap()
        XCTAssertTrue(child.waitForExistence(timeout: 5), "opening shows them again")

        // The pill's own text: the row's children are separate elements now (its pause button is
        // one), so "a label containing BLOCKED" no longer names one element.
        let pill = app.staticTexts["BLOCKED"]
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
        pill.tap()
        XCTAssertTrue(app.navigationBars.buttons["Sessions"].waitForExistence(timeout: 5),
                      "the rest of the row pushes the intake screen")
        add(XCTAttachment(screenshot: app.screenshot()))
    }
}
