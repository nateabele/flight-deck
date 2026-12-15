import XCTest

/// A long press on any block of the conversation selects text where it sits.
///
/// It used to lift the block — a code panel, a list, a whole message — out of the list into a
/// context menu holding one Copy. The proof that the press now lands in a text view is the menu
/// it raises: a selection's edit menu, which carries Reply beside Copy, where the context menu
/// carried Copy alone. A tool card also has to keep opening its detail screen on a plain tap,
/// since its text is now a text view inside the row's `NavigationLink`.
///
/// Drives `UITestHarness.selectableTimeline`: one message per kind of block in the real screen.
final class TimelineSelectionUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["-UITestHarness", "selectableTimeline"]
        app.launch()
    }

    /// The row whose accessibility label contains `text`. Rows combine their children into one
    /// element, so the row, not its text view, is what a query can find.
    private func row(containing text: String) -> XCUIElement {
        let element = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: 20), "no row reads \(text)")
        return element
    }

    /// Scrolls the conversation until `element` sits clear of the navigation bar and the
    /// composer. The screen opens at its newest message, so the first rows start above the bar.
    private func reveal(_ element: XCUIElement) {
        let top = app.navigationBars["Harness"].frame.maxY + 8
        let bottom = app.windows.firstMatch.frame.maxY - 140
        let middle = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        for _ in 0..<8 {
            let frame = element.frame
            if frame.minY >= top, frame.maxY <= bottom { return }
            let dy: CGFloat = frame.minY < top ? 220 : -220
            middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: dy)))
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        }
    }

    private func press(_ element: XCUIElement, dx: CGFloat = 70, dy: CGFloat) {
        element.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: dx, dy: dy))
            .press(forDuration: 1.2)
    }

    private func menuItem(_ title: String) -> XCUIElement {
        let item = app.menuItems[title]
        return item.exists ? item : app.buttons[title]
    }

    private func waitForMenuItem(_ title: String, timeout: TimeInterval = 4) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if app.menuItems[title].exists || app.buttons[title].exists { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return false
    }

    private func dismissMenu() {
        // A tap in the navigation bar's empty middle clears the selection without opening a row.
        app.navigationBars.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func assertSelects(_ label: String, dy: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        let target = row(containing: label)
        reveal(target)
        press(target, dy: dy)
        snapshot("press-\(label)")
        XCTAssertTrue(waitForMenuItem("Reply"),
                      "a long press on \"\(label)\" raised no selection menu with Reply", file: file, line: line)
        XCTAssertTrue(app.navigationBars["Harness"].exists,
                      "a long press on \"\(label)\" navigated away", file: file, line: line)
        dismissMenu()
    }

    func testALongPressSelectsInsideEveryBlock() {
        assertSelects("Prose paragraph one", dy: 34)
        assertSelects("selectable code", dy: 40)
        assertSelects("list item alpha", dy: 34)
        assertSelects("quoted wisdom", dy: 34)
        assertSelects("ls -la Sources", dy: 38)
    }

    func testATableCellSelectsInPlace() {
        let table = row(containing: "tablecell")
        reveal(table)
        press(table, dx: 40, dy: 71)
        snapshot("press-table")
        // A table cell has no Reply (the grid has no composer to quote into), so the check is
        // the system's edit menu; the screenshot shows the cell was not lifted.
        XCTAssertTrue(waitForMenuItem("Copy"), "a long press on a table cell raised no edit menu")
        XCTAssertTrue(app.navigationBars["Harness"].exists)
    }

    func testATapOnAToolCardStillOpensItsDetailScreen() {
        let card = row(containing: "ls -la Sources")
        card.tap()
        XCTAssertTrue(app.navigationBars["Harness"].waitForNonExistence(timeout: 5),
                      "a tap on the tool card did not open its detail screen")
        snapshot("tool-detail")
    }
}
