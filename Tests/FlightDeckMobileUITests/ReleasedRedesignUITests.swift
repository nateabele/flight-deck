import XCTest

/// Taps through the released-intake screens (`ReleasedRedesignHarness`: the real `IntakeScreen` on a
/// 66-task, 19-wave plan whose gate holds 61 tasks and whose agent QuietChapel waits on an answer):
/// the Now tab, the Map, the List and the task screens they open. Every step attaches a screenshot.
///
/// Elements are found by their accessibility labels, which is also what VoiceOver reads: a control
/// that cannot be found here by what it says is one a person cannot find either.
final class ReleasedRedesignUITests: XCTestCase {
    private let blockedTitle = "Wire the session cache"
    private let lastTitle = "Seal the release notes"
    private let gateTitle = "External: Security S1 landed on master"

    override func setUp() { continueAfterFailure = false }

    // MARK: - Helpers

    private func launch(_ variant: String = "blocked", _ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-UITestHarness", "releasedRedesign", "-ReleasedVariant", variant] + extra
        app.launch()
        XCTAssertTrue(app.segmentedControls.firstMatch.waitForExistence(timeout: 30), "the intake screen opens")
        return app
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The first element, of any type, whose label starts with `prefix`.
    private func el(_ app: XCUIApplication, _ prefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    private func exists(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: timeout), what, file: file, line: line)
    }

    private func gone(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line) {
        let done = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: timeout), .completed, what, file: file, line: line)
    }

    /// Drags the list up until `element` can be tapped.
    private func scrollTo(_ app: XCUIApplication, _ element: XCUIElement, up: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        var tries = 0
        while !(element.exists && element.isHittable) && tries < 14 {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.8 : 0.3))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.35 : 0.8))
            from.press(forDuration: 0.05, thenDragTo: to)
            tries += 1
        }
        XCTAssertTrue(element.exists && element.isHittable, "scrolled to \(element)", file: file, line: line)
    }

    private func pick(_ app: XCUIApplication, _ tab: String) {
        let button = app.segmentedControls.firstMatch.buttons[tab]
        exists(button, "the \(tab) tab")
        button.tap()
    }

    private func back(_ app: XCUIApplication) {
        app.navigationBars.buttons.element(boundBy: 0).tap()
    }

    private func header(_ app: XCUIApplication, _ prefix: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    private func chip(_ app: XCUIApplication, _ wave: Int) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Wave \(wave),")).firstMatch
    }

    // MARK: - Now

    func testOpensOnNowAndSaysWhatTheIntakeIsDoing() {
        let app = launch()
        let picker = app.segmentedControls.firstMatch
        XCTAssertEqual(picker.buttons.count, 3, "Now | Map | List")
        for tab in ["Now", "Map", "List"] { XCTAssertTrue(picker.buttons[tab].exists, "\(tab) tab") }
        XCTAssertTrue(picker.buttons["Now"].isSelected, "a released intake opens on Now")
        // The status box says what the tasks are doing, never the planning tape's last word.
        exists(app.staticTexts["BLOCKED · YOUR TURN"], "the status box reads the execution word")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'REVIEW'")).firstMatch.exists, "no REVIEW over a released plan")
        let summary = el(app, "Blocked. 3 of 66 done")
        exists(summary, "the summary card reads the state and \"3 of 66 done\"")
        // "≥": something outside the plan (the gate) is still open, so the time is a floor.
        XCTAssertEqual(summary.value as? String, "ETA ≥ ~1h 15m", "the card carries an ETA")
        shot(app, "now-top")
    }

    func testNeedsYouCardNamesTheAgentAndItsQuestion() {
        let app = launch()
        exists(app.staticTexts.matching(NSPredicate(format: "label ==[c] 'Needs you · 2'")).firstMatch, "the section counts the blocked task and the gate")
        let row = el(app, "Blocked, \(blockedTitle)")
        exists(row, "the blocked task's row")
        XCTAssertEqual(row.value as? String, "Blocked · QuietChapel asked you 14 m ago")
        exists(app.staticTexts["Two designs fit the cache. Which key should it use?"], "the agent's question")
        exists(app.buttons["Reply"], "Reply")
        exists(app.buttons["Open task"], "Open task")
        shot(app, "now-needs-you")
    }

    func testReplyFlowSendsAndTheTaskLeavesNeedsYou() {
        let app = launch()
        exists(app.buttons["Reply"], "Reply")
        app.buttons["Reply"].tap()
        let sheet = app.navigationBars["Reply"]
        exists(sheet, "the reply sheet")
        exists(app.staticTexts[blockedTitle], "the sheet names the task")
        shot(app, "reply-sheet-open")
        let send = app.buttons["Send to QuietChapel"]
        exists(send, "Send")
        XCTAssertFalse(send.isEnabled, "Send waits for an answer")
        let option = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Per tenant'")).firstMatch
        exists(option, "the choice field's options")
        option.tap()
        shot(app, "reply-sheet-picked")
        XCTAssertTrue(send.isEnabled, "an answer enables Send")
        send.tap()
        gone(sheet, "the sheet closes after the send")
        // After the refresh the Mac shows the task running and nothing waiting on you.
        gone(el(app, "Blocked, \(blockedTitle)"), "the task leaves Needs you")
        exists(app.staticTexts.matching(NSPredicate(format: "label ==[c] 'Needs you · 1'")).firstMatch, "only the gate is left")
        exists(el(app, "Running, \(blockedTitle)"), "the task now runs")
        exists(app.staticTexts["EXECUTING"], "the status box follows")
        shot(app, "reply-sent")
    }

    func testOpenTaskAndTheGateCardOpenTheirTaskScreens() {
        let app = launch()
        exists(app.buttons["Open task"], "Open task")
        app.buttons["Open task"].tap()
        exists(app.navigationBars["Task"], "the task screen")
        exists(app.staticTexts[blockedTitle], "it is the blocked task")
        exists(app.staticTexts["Blocked"], "its Blocked section")
        shot(app, "task-blocked")
        back(app)
        let gate = el(app, "Gate, \(gateTitle)")
        exists(gate, "the gate card")
        scrollTo(app, gate)
        shot(app, "now-gate")
        gate.tap()
        exists(app.navigationBars["Task"], "the gate's task screen")
        exists(app.staticTexts[gateTitle], "it is the gate")
        shot(app, "task-gate")
        exists(app.staticTexts["Outside the swarm. Holds 61 tasks until it lands."], "the gate's screen says what it holds")
        exists(app.staticTexts["Gate"], "and calls itself a gate")
        exists(app.staticTexts["Needed by"], "and lists what waits on it")
        back(app)
        exists(app.segmentedControls.firstMatch, "back on the intake")
    }

    func testWaitingAndDoneSectionsExpandAndCollapse() {
        let app = launch()
        let waiting = app.buttons["Show waiting tasks"]
        scrollTo(app, waiting)
        shot(app, "now-collapsed")
        waiting.tap()
        let group = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Waiting on \(gateTitle)'")).firstMatch
        exists(group, "waiting tasks group under what holds them")
        XCTAssertTrue(group.label.hasSuffix("· 61"), "the gate's group counts 61, got \(group.label)")
        shot(app, "now-waiting-open")
        let hide = app.buttons["Hide waiting tasks"]
        scrollTo(app, hide, up: false)
        hide.tap()
        gone(group, "Hide collapses the group")
        exists(app.buttons["Show waiting tasks"], "and Show is back")

        let done = app.buttons["Show done tasks"]
        scrollTo(app, done)
        done.tap()
        exists(el(app, "Done, "), "finished rows")
        shot(app, "now-done-open")
        let hideDone = app.buttons["Hide done tasks"]
        scrollTo(app, hideDone, up: false)
        hideDone.tap()
        gone(el(app, "Done, "), "Hide collapses the done rows")
    }

    func testTapARowOpensItsTaskAndBackKeepsTheSection() {
        let app = launch()
        let done = app.buttons["Show done tasks"]
        scrollTo(app, done)
        done.tap()
        let row = el(app, "Done, ")
        exists(row, "a done row")
        scrollTo(app, row)
        let title = String(row.label.dropFirst("Done, ".count))
        row.tap()
        exists(app.navigationBars["Task"], "the task screen")
        exists(app.staticTexts[title], "it is the row's task")
        shot(app, "task-from-row")
        back(app)
        exists(app.buttons["Hide done tasks"], "the section stays open on return")
    }

    func testTheWaitingVariantNamesWhatItWaitsOn() {
        let app = launch("waiting")
        exists(app.staticTexts["WAITING ON SECURITY S1"], "the status box names what holds the intake")
        exists(el(app, "Waiting. 4 of 66 done"), "the summary reads Waiting")
        exists(app.staticTexts["Waiting on Security S1"], "and the card says on what")
        exists(app.staticTexts.matching(NSPredicate(format: "label ==[c] 'Needs you · 1'")).firstMatch, "the gate needs you")
        shot(app, "now-waiting-variant")
    }

    // MARK: - Map

    func testMapHeaderChipsAndPaging() {
        let app = launch()
        pick(app, "Map")
        let first = header(app, "Wave 1 of 19")
        exists(first, "the header line over wave 1")
        shot(app, "map-wave-1")
        XCTAssertTrue(chip(app, 1).isSelected, "the chip for wave 1 is selected")
        XCTAssertTrue(app.buttons["Wave 1"].exists || chip(app, 1).label.hasPrefix("Wave 1"), "the selected chip is named")
        // One line: a footnote's line is about 16pt.
        XCTAssertLessThan(first.frame.height, 24, "the header is one line, got \(first.frame)")
        XCTAssertTrue(first.label.contains("3 done"), "it counts the wave's states, got \(first.label)")
        XCTAssertFalse(app.buttons["Open task"].exists, "no card is open by default")

        let five = chip(app, 5)
        exists(five, "the chip for wave 5")
        five.tap()
        exists(header(app, "Wave 5 of 19"), "a chip tap turns to its wave")
        XCTAssertTrue(chip(app, 5).isSelected, "the tapped chip is selected")
        XCTAssertTrue(chip(app, 5).isHittable, "and in view")
        shot(app, "map-wave-5")

        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.75))
        let left = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.75))
        right.press(forDuration: 0.05, thenDragTo: left)
        exists(header(app, "Wave 6 of 19"), "a swipe turns to wave 6")
        XCTAssertTrue(chip(app, 6).isSelected, "selection follows the swipe")
        XCTAssertTrue(chip(app, 6).isHittable, "the chip follows into view")
        shot(app, "map-wave-6")
        for _ in 0..<7 { right.press(forDuration: 0.05, thenDragTo: left) }
        exists(header(app, "Wave 13 of 19"), "seven more swipes reach wave 13")
        XCTAssertTrue(chip(app, 13).isSelected)
        XCTAssertTrue(chip(app, 13).isHittable, "the strip scrolled to wave 13")
        shot(app, "map-wave-13")
        left.press(forDuration: 0.05, thenDragTo: right)
        exists(header(app, "Wave 12 of 19"), "and back")
        XCTAssertTrue(chip(app, 12).isSelected)
        // A chip tap after swipes: the pager and the strip agree.
        chip(app, 2).tap()
        exists(header(app, "Wave 2 of 19"), "a chip tap after swiping")
        XCTAssertTrue(chip(app, 2).isSelected)
        shot(app, "map-wave-2")
        left.press(forDuration: 0.05, thenDragTo: right)
        exists(header(app, "Wave 1 of 19"), "a swipe back after a chip tap")
        XCTAssertTrue(chip(app, 1).isSelected)
    }

    func testMapCardHopsAndFolds() {
        let app = launch()
        pick(app, "Map")
        exists(header(app, "Wave 1 of 19"), "wave 1")
        // The fold: 3 finished tasks in one row.
        let fold = app.buttons["3 done"]
        exists(fold, "the folded finished tasks")
        XCTAssertEqual(fold.value as? String, "Collapsed")
        fold.tap()
        XCTAssertEqual(app.buttons["3 done"].value as? String, "Expanded", "a tap on the fold expands it")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label CONTAINS ', Done'")).count, 3, "the three finished tasks are listed")
        shot(app, "map-fold-open")
        app.buttons["3 done"].tap()
        XCTAssertEqual(app.buttons["3 done"].value as? String, "Collapsed", "and folds again")

        // The gate row is amber and says what it holds.
        let gate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", gateTitle)).firstMatch
        exists(gate, "the gate's row")
        XCTAssertTrue(gate.label.contains("holds 61"), "it says what it holds, got \(gate.label)")
        shot(app, "map-gate-row")

        // A task's card, and a hop to what it unblocks.
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", blockedTitle)).firstMatch
        exists(row, "the blocked task's row")
        row.tap()
        exists(app.buttons["Open task"], "the card opens with Open task")
        exists(app.staticTexts.matching(NSPredicate(format: "label ==[c] 'Starts first · unblocks 1'")).firstMatch, "and what it unblocks")
        Thread.sleep(forTimeInterval: 1)
        shot(app, "map-card-blocked")
        let hop = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", lastTitle)).firstMatch
        exists(hop, "the unblocked task as a row")
        hop.tap()
        exists(header(app, "Wave 19 of 19"), "the hop turns to the task's wave")
        XCTAssertTrue(chip(app, 19).isSelected, "and its chip")
        exists(app.staticTexts[lastTitle], "the hopped-to task's card is open")
        exists(app.staticTexts.matching(NSPredicate(format: "label ==[c] 'Waits on 1'")).firstMatch, "with what it waits on")
        shot(app, "map-card-hopped")
        // And back: the task it waits on opens on its own wave.
        let wait = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", blockedTitle)).firstMatch
        exists(wait, "the task it waits on")
        wait.tap()
        exists(header(app, "Wave 1 of 19"), "the hop back turns to wave 1")
        exists(app.staticTexts.matching(NSPredicate(format: "label ==[c] 'Starts first · unblocks 1'")).firstMatch, "with that task open")
        XCTAssertTrue(chip(app, 1).isSelected)
        shot(app, "map-card-hopped-back")
        // Open task from the card pushes the task screen.
        app.buttons["Open task"].tap()
        exists(app.navigationBars["Task"], "Open task from the card")
        exists(app.staticTexts[blockedTitle], "the same task")
        back(app)
        exists(header(app, "Wave 1 of 19"), "the map is where it was")
    }

    func testBannerOnMapAndListOpensTheReply() {
        let app = launch()
        for tab in ["Map", "List"] {
            pick(app, tab)
            let banner = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'QuietChapel is waiting on you'")).firstMatch
            exists(banner, "the banner on \(tab)")
            XCTAssertTrue(banner.label.contains(blockedTitle), "it names the task, got \(banner.label)")
            shot(app, "banner-\(tab.lowercased())")
            banner.tap()
            exists(app.navigationBars["Reply"], "the banner opens the reply on \(tab)")
            exists(app.staticTexts[blockedTitle], "for that task")
            app.navigationBars["Reply"].buttons["Cancel"].tap()
            gone(app.navigationBars["Reply"], "Cancel closes it")
        }
    }

    // MARK: - List

    func testListRowsCarryStateWordsAndOpenTheirTask() {
        let app = launch()
        pick(app, "List")
        let gate = el(app, "Gate, \(gateTitle)")
        exists(gate, "the gate leads the list")
        XCTAssertTrue((gate.value as? String ?? "").contains("holds 61"), "and says what it holds")
        let blocked = el(app, "Blocked, \(blockedTitle)")
        exists(blocked, "a blocked row names its state")
        exists(el(app, "Done, "), "done rows say Done")
        shot(app, "list-top")
        gate.tap()
        exists(app.navigationBars["Task"], "a list row opens its task")
        back(app)
        el(app, "Blocked, \(blockedTitle)").tap()
        exists(app.navigationBars["Task"], "a second row opens its task")
        exists(app.staticTexts[blockedTitle], "the right one")
        back(app)
        scrollTo(app, el(app, "Waiting, "))
        shot(app, "list-waiting")
    }

    // MARK: - Review

    func testReviewVariantHasMapAndListAndDropUndo() {
        let app = launch("review")
        let picker = app.segmentedControls.firstMatch
        XCTAssertEqual(picker.buttons.count, 2, "Map | List")
        XCTAssertFalse(picker.buttons["Now"].exists, "no Now over a plan in review")
        XCTAssertTrue(picker.buttons["Map"].isSelected, "it opens on the map")
        exists(header(app, "Wave 1 of 19"), "on wave 1")
        shot(app, "review-map")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Wire tenant records")).firstMatch
        exists(row, "the first task's row")
        row.tap()
        exists(app.buttons["Open task"], "the card opens")
        exists(app.buttons["Drop"], "with Drop")
        shot(app, "review-card")
        app.buttons["Drop"].tap()
        exists(app.buttons["Undo"], "a dropped row offers Undo")
        shot(app, "review-dropped")
        app.buttons["Undo"].tap()
        gone(app.buttons["Undo"], "Undo brings it back")
        shot(app, "review-undone")
        pick(app, "List")
        exists(app.buttons["Release 66 New Tasks"], "the Release bar stays pinned")
        shot(app, "review-list")
    }

    // MARK: - Large type, dark

    func testLargeTypeKeepsTheMapReadable() {
        let app = launch("blocked", ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        shot(app, "ax-now")
        pick(app, "Map")
        let head = header(app, "Wave 1 of 19")
        exists(head, "the header")
        shot(app, "ax-map")
        let strip = chip(app, 1)
        exists(strip, "the chip strip")
        XCTAssertTrue(strip.isHittable, "the chip is usable")
        XCTAssertGreaterThanOrEqual(strip.frame.height, 44, "a chip keeps its tap target")
        XCTAssertLessThanOrEqual(strip.frame.maxY, head.frame.minY + 1, "the header sits under the strip, not over it: \(strip.frame) \(head.frame)")
        // Two lines at most, broken between words.
        XCTAssertLessThan(head.frame.height, 3 * 22, "the header is at most two lines, got \(head.frame)")
        let fold = app.buttons["3 done"]
        exists(fold, "the first page's fold")
        XCTAssertLessThanOrEqual(head.frame.maxY, fold.frame.minY + 1, "no row over the header: \(head.frame) \(fold.frame)")
        let two = chip(app, 2)
        XCTAssertTrue(two.exists)
        XCTAssertLessThanOrEqual(strip.frame.maxX, two.frame.minX + 1, "neighbouring chips do not overlap")
        two.tap()
        exists(header(app, "Wave 2 of 19"), "a chip tap works at this size")
        XCTAssertTrue(chip(app, 2).isHittable)
        shot(app, "ax-map-wave-2")
        pick(app, "List")
        shot(app, "ax-list")
    }

    func testDarkAppearance() {
        let app = launch("blocked", ["-ReleasedDark", "YES"])
        shot(app, "dark-now")
        pick(app, "Map")
        exists(header(app, "Wave 1 of 19"), "the map")
        shot(app, "dark-map")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", blockedTitle)).firstMatch.tap()
        exists(app.buttons["Open task"], "the card opens")
        Thread.sleep(forTimeInterval: 1)
        shot(app, "dark-map-card")
        pick(app, "List")
        shot(app, "dark-list")
        el(app, "Gate, \(gateTitle)").tap()
        shot(app, "dark-task")
    }
}
