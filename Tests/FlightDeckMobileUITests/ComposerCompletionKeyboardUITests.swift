import XCTest

/// The composer against the keyboard while the slash-command list is open: the field stays on
/// the keyboard and the list stays below the navigation bar. **The defect shows only on iOS 18**
/// (see `KeyboardLiftedInset`), so a pass on a later simulator does not prove the fix.
final class ComposerCompletionKeyboardUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    func testTheFieldStaysOnTheKeyboardWhileTheListIsOpen() {
        let (app, field) = launch()
        let before = field.frame.maxY
        assertOnKeyboard(app, field)

        field.typeText("/c")
        let first = app.buttons["completion-clear"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        sleep(1)
        attach(app, "list")
        XCTAssertEqual(field.frame.maxY, before, accuracy: 2, "opening the list moved the field")
        XCTAssertGreaterThanOrEqual(first.frame.minY, app.navigationBars.element.frame.maxY,
                                    "the list's top is under the navigation bar")

        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 2))
        sleep(1)
        XCTAssertEqual(field.frame.maxY, before, accuracy: 2, "closing the list moved the field")
    }

    /// The inset itself, with something tall in it that cannot shrink.
    func testATallRigidInsetStaysOnTheKeyboard() {
        let (app, field) = launch("-UITestTall", "YES")
        let before = field.frame.maxY
        field.typeText("x")
        sleep(1)
        attach(app, "rigid")
        XCTAssertEqual(field.frame.maxY, before, accuracy: 2, "a tall inset moved the field")
    }

    /// The harness with the keyboard up and settled.
    private func launch(_ arguments: String...) -> (XCUIApplication, XCUIElement) {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestHarness", "composerCompletions"] + arguments
        app.launch()
        let field = app.textViews["composer-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.tap()
        // A simulator with a hardware keyboard attached keeps the software one off screen until
        // something is typed, so a letter is typed and deleted before anything is measured.
        field.typeText("a")
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(app.keyboards.element.waitForExistence(timeout: 10))
        sleep(2)
        return (app, field)
    }

    /// XCUITest's keyboard frame leaves out the 44pt suggestion bar drawn above it.
    private func assertOnKeyboard(_ app: XCUIApplication, _ field: XCUIElement) {
        let gap = app.keyboards.element.frame.minY - field.frame.maxY
        XCTAssertGreaterThanOrEqual(gap, 0, "the field is under the keyboard")
        XCTAssertLessThanOrEqual(gap, 70, "the field floats above the keyboard")
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
