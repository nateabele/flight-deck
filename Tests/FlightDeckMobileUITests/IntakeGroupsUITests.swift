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
