import XCTest

/// The Ask thread screen (`ThreadScreen`) driven with real taps, over `AskThreadHarness`'s stub
/// Mac: one running turn with steps, Stop, a queued message, Resolve, and the states of an older
/// and a silent Mac. A screenshot is attached at every step.
final class AskThreadUITests: XCTestCase {
    private var app: XCUIApplication!
    private var shots = 0

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    /// The device keeps its appearance between tests, so a test that went dark puts it back.
    override func tearDown() { XCUIDevice.shared.appearance = .light }

    // MARK: Helpers

    private func launch(_ variant: String = "live", _ extra: [String] = []) {
        app.launchArguments += ["-UITestHarness", "askThread", "-AskThread", variant] + extra
        app.launch()
        dismissSystemAlert()
    }

    /// The suite shares one simulator, and a permission prompt an earlier test class left pending
    /// (the pairing screen's camera) comes up over whatever launches next: nothing under it is
    /// hittable. Answer it before looking at the screen.
    private func dismissSystemAlert() {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 3) {
            let deny = alert.buttons["Don’t Allow"]
            if deny.exists { deny.tap() } else { alert.buttons.firstMatch.tap() }
        }
    }

    private func shot(_ name: String) {
        shots += 1
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = String(format: "%02d-%@", shots, name)
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func labelled(_ prefix: String) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix))
    }

    /// How many status pills start with `prefix`. The pill is one element, but its own text is a
    /// child of the same label, so a label query counts it twice.
    private func statuses(_ prefix: String) -> Int {
        app.descendants(matching: .any).matching(identifier: "thread-status")
            .matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).count
    }

    private var pill: XCUIElement { labelled("Answering").firstMatch }
    private var stop: XCUIElement { app.buttons["Stop answering"] }
    private var card: XCUIElement { app.otherElements["thread-running-card"] }
    private var composer: XCUIElement { app.textFields["Add to your question…"] }

    private func waitUntil(_ timeout: TimeInterval, _ message: String, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTFail(message)
    }

    private func openThread(_ variant: String = "live", _ extra: [String] = []) {
        launch(variant, extra)
        XCTAssertTrue(pill.waitForExistence(timeout: 20), "the answering status shows")
        shot("opened")
    }

    // MARK: Answering

    func testAnsweringCardHasOneStatusALiveTimerGrowingStepsAndStop() {
        openThread()
        XCTAssertEqual(statuses("Answering"), 1, "exactly one Answering status")
        XCTAssertTrue(card.exists, "the running card is one element")

        let first = pill.label
        waitUntil(5, "the timer advances (\(first))") { pill.label != first }
        shot("timer-advanced")

        let done = labelled("Done:")
        let before = done.count
        XCTAssertGreaterThanOrEqual(before, 3, "three finished steps at the start")
        waitUntil(8, "a step arrives (\(before) done)") { done.count > before }
        shot("step-arrived")

        XCTAssertTrue(stop.exists)
        XCTAssertTrue(stop.isHittable, "Stop is hittable")
        let c = card.frame, s = stop.frame
        XCTAssertLessThanOrEqual(abs(c.maxX - s.maxX), 20, "Stop sits at the card's right edge: \(c) \(s)")
        XCTAssertLessThanOrEqual(abs(c.maxY - s.maxY), 20, "Stop sits at the card's bottom: \(c) \(s)")
    }

    func testCardDoesNotJumpWhenAStepArrives() {
        openThread()
        let done = labelled("Done:")
        let before = done.count
        let top = card.frame.minY
        waitUntil(8, "a step arrives") { done.count > before }
        XCTAssertEqual(card.frame.minY, top, accuracy: 60, "the card's top stays near where it was (it may scroll to keep the end in view)")
        XCTAssertTrue(stop.isHittable)
        shot("after-step")
    }

    func testStopEndsTheTurnAndKeepsItsSteps() {
        openThread()
        let finished = labelled("Done:").count
        let row = labelled("Done: Searched for").firstMatch
        let rowHeight = row.frame.height
        stop.tap()
        shot("stop-tapped")
        XCTAssertEqual(row.frame.height, rowHeight, accuracy: 1, "pressing Stop does not re-wrap the steps")
        let stopping = app.staticTexts["Stopping…"].exists || !stop.isEnabled || app.buttons["Stopping"].exists
        XCTAssertTrue(stopping || labelled("Stopped by you").count > 0, "Stop shows it is working or already done")
        XCTAssertTrue(labelled("Stopped by you").firstMatch.waitForExistence(timeout: 15), "Stopped by you appears")
        shot("stopped")
        XCTAssertFalse(stop.exists, "Stop is gone")
        XCTAssertEqual(statuses("Answering"), 0, "nothing is answering")
        XCTAssertGreaterThanOrEqual(labelled("Done:").count, min(finished, 3), "the finished steps are kept")
        XCTAssertFalse(labelled("In progress:").firstMatch.exists, "the step in progress is not listed as live")
    }

    // MARK: Composer

    func testMessageSentWhileAnsweringIsQueuedThenBecomesATurn() {
        openThread()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("And what about bursts?")
        XCTAssertTrue(app.staticTexts["Sent after this answer finishes"].waitForExistence(timeout: 5), "the caption shows")
        shot("typed")
        app.buttons["Send"].tap()
        shot("sent")
        let queued = labelled("You: And what about bursts?").firstMatch
        XCTAssertTrue(queued.waitForExistence(timeout: 10), "the message shows as a bubble")
        XCTAssertTrue(queued.label.contains("Queued"), "it is marked Queued: \(queued.label)")
        shot("queued")

        if app.keyboards.count > 0 { app.navigationBars.firstMatch.tap() }
        XCTAssertTrue(stop.waitForHittable(10), "Stop is reachable with a message queued")
        stop.tap()
        XCTAssertTrue(labelled("Stopped by you").firstMatch.waitForExistence(timeout: 15))
        shot("stopped-queued-starts")
        XCTAssertTrue(labelled("Answering").firstMatch.waitForExistence(timeout: 10), "the queued message starts its turn")
        XCTAssertFalse(queued.label.contains("Queued"), "and is no longer queued: \(queued.label)")
        let answer = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Yes. An idle pool'")).firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 20), "and gets answered")
        shot("answered")
    }

    // MARK: Menu, Show in plan

    func testResolveIsInTheMenuNotTheNavBarWhileAnswering() {
        openThread()
        XCTAssertFalse(app.navigationBars.buttons["Resolve"].exists, "no Resolve in the nav bar")
        XCTAssertFalse(app.buttons["Resolve"].exists, "and none on the page while answering")
        let more = app.buttons["More"]
        XCTAssertTrue(more.exists, "the ⋯ menu is there")
        more.tap()
        shot("menu-open")
        let resolve = app.buttons["Resolve"]
        XCTAssertTrue(resolve.waitForExistence(timeout: 5), "Resolve is in the menu")
        resolve.tap()
        XCTAssertTrue(app.staticTexts["Resolved"].waitForExistence(timeout: 10), "the thread resolves")
        shot("resolved")
        XCTAssertFalse(labelled("You: Could the pools").firstMatch.label.contains("Queued"),
                       "a resolved thread's unanswered message is not left marked Queued")
        XCTAssertFalse(more.exists, "the menu goes with it")
        XCTAssertFalse(composer.exists, "and so does the composer")
    }

    func testShowInPlanIsTappable() {
        openThread()
        let link = app.buttons["Show in plan ›"]
        XCTAssertTrue(link.exists, "the anchor has a block, so Show in plan shows")
        XCTAssertTrue(link.isHittable)
        link.tap()
        shot("show-in-plan")
        XCTAssertEqual(app.state, .runningForeground)
        let back = app.navigationBars.buttons.element(boundBy: 0)
        if back.exists, !app.navigationBars["Ask"].exists {
            back.tap()
            XCTAssertTrue(pill.waitForExistence(timeout: 10), "coming back lands on the thread")
            shot("back-from-plan")
        }
    }

    // MARK: Other Macs

    func testOlderMacHasNoStopNoStepsButOneStatus() {
        openThread("older")
        XCTAssertEqual(statuses("Answering"), 1)
        XCTAssertFalse(stop.exists, "no Stop on a Mac that cannot stop")
        XCTAssertEqual(labelled("Done:").count, 0, "no steps")
        XCTAssertEqual(labelled("In progress:").count, 0)
        shot("older-mac")
    }

    func testSilentMacTurnsAmber() {
        launch("silent", ["-AskSilenceLimit", "4"])
        let amber = labelled("No word from your Mac").firstMatch
        XCTAssertTrue(amber.waitForExistence(timeout: 20), "the amber state shows")
        XCTAssertEqual(statuses("Answering"), 0, "in place of the Answering pill")
        shot("silent-mac")
    }

    // MARK: Look

    func testLargeTypeKeepsStopInsideTheCardAndNothingOverlaps() {
        openThread("live", ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        XCTAssertTrue(stop.exists)
        let c = card.frame, s = stop.frame
        XCTAssertTrue(c.insetBy(dx: -1, dy: -1).contains(s), "Stop is inside the card: \(c) \(s)")
        let pillFrame = pill.frame
        XCTAssertFalse(pillFrame.intersects(s), "the status does not overlap Stop: \(pillFrame) \(s)")
        let steps = labelled("Done:").allElementsBoundByIndex.map { $0.frame }
        for step in steps where step.height > 0 {
            XCTAssertFalse(step.intersects(s), "a step does not overlap Stop: \(step) \(s)")
        }
        XCTAssertTrue(stop.isHittable)
        shot("large-type")
        app.swipeUp()
        shot("large-type-scrolled")
    }

    func testDarkAppearance() {
        XCUIDevice.shared.appearance = .dark
        openThread()
        XCTAssertTrue(stop.isHittable)
        shot("dark")
        XCUIDevice.shared.appearance = .light
        shot("light")
    }
}

private extension XCUIElement {
    func waitForHittable(_ timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if exists, isHittable { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return false
    }
}
