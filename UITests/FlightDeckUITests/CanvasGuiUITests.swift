import XCTest

/// The native consent alert of the Canvas project adapter, answered by PHYSICAL input: this process is the XCUITest runner, which the
/// window server accepts mouse and keyboard events from, and the alert is shown by production `CanvasAdapterAlertPrompter` through the
/// production `CanvasAdapterConsentGate` in a separate app (`Tests/CanvasWebKit/CanvasGuiWebKit.swift`, `--consent-ui`), which this test
/// launches by URL. Why a separate app: the Flight Deck app under UI-test isolation (`-FlightDeckResetState`) has Canvas switched off and no
/// control socket, so no agent can ask for a project's code to run in it; and a plain test process on the UI-test Mac may not post events
/// (`CGPreflightPostEventAccess` is false there).
///
/// Run by `scripts/test-canvas-gui-ui.sh`, which builds and ships the app and sets TEST_RUNNER_CANVAS_GUI_APP (skipped without it).
final class CanvasGuiUITests: XCTestCase {
    private var appPath: String? { ProcessInfo.processInfo.environment["CANVAS_GUI_APP"] }

    private func waitFor(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return condition()
    }
    private func rows(_ path: String) -> [[String: Any]] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
    private func row(_ path: String, _ step: String, key: String) -> [String: Any]? {
        rows(path).first { ($0["step"] as? String) == step && $0[key] != nil }
    }

    private func run(variant: String) throws {
        let appPath = try XCTUnwrap(self.appPath)
        let results = "/tmp/canvas-consent-ui-\(variant)-\(getpid()).jsonl"
        try? FileManager.default.removeItem(atPath: results)
        let app = XCUIApplication(url: URL(fileURLWithPath: appPath))
        app.launchArguments = ["--consent-ui", results] + (variant == "modal" ? ["--modal"] : [])
        app.launch()
        app.activate()
        defer { app.terminate() }
        XCTAssertTrue(waitFor(timeout: 20) { !self.rows(results).isEmpty }, "\(variant): the app never started")

        // Scoped to the alert: an unscoped query also returns the Touch Bar's copies of the buttons, which cannot be clicked.
        let alert = variant == "sheet" ? app.sheets.firstMatch : app.dialogs.firstMatch
        let allow = alert.buttons["Allow"], cancel = alert.buttons["Cancel"]
        let plan: [(String, String, () -> Void)] = [
            ("cancel-click", "a click on Cancel", { cancel.click() }),
            ("return-key", "the Return key", { app.typeKey(.return, modifierFlags: []) }),
            ("allow-click", "a click on Allow", { allow.click() }),
            ("new-hash-cancel", "a click on Cancel for a new hash", { cancel.click() }),
        ]
        for (step, what, act) in plan {
            XCTAssertTrue(waitFor(timeout: 30) { self.row(results, step, key: "asked") != nil }, "\(variant) \(step): the alert was never requested. Results: \(self.rows(results))")
            XCTAssertTrue(allow.waitForExistence(timeout: 10) && cancel.exists, "\(variant) \(step): no Allow and Cancel buttons on screen")
            if step == "cancel-click" {
                let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = "consent-\(variant)-alert"; shot.lifetime = .keepAlways; add(shot)
            }
            act()
            XCTAssertTrue(waitFor(timeout: 30) { self.row(results, step, key: "outcome") != nil }, "\(variant) \(step): \(what) was never heard by the gate. Results: \(self.rows(results))")
        }
        XCTAssertTrue(waitFor(timeout: 30) { self.rows(results).contains { $0["done"] as? Bool == true } }, "\(variant): the run did not finish. Results: \(rows(results))")

        // What each physical answer did.
        for step in ["cancel-click", "return-key", "allow-click", "new-hash-cancel"] {
            let asked = try XCTUnwrap(row(results, step, key: "asked"), "\(variant) \(step) asked")
            XCTAssertEqual(Set(asked["buttons"] as? [String] ?? []), ["Allow", "Cancel"], "\(variant) \(step): the alert's buttons")
            XCTAssertEqual(asked["defaultButton"] as? String, "Cancel", "\(variant) \(step): the default button must be Cancel")
            XCTAssertEqual(asked["allowKeyEquivalent"] as? String, "", "\(variant) \(step): Allow must not answer Return")
        }
        func result(_ step: String) throws -> [String: Any] { try XCTUnwrap(row(results, step, key: "outcome"), "\(variant) \(step) outcome") }
        XCTAssertEqual(try result("cancel-click")["outcome"] as? String, "denied", "\(variant): a click on Cancel")
        XCTAssertEqual(try result("cancel-click")["recorded"] as? Bool, false)
        XCTAssertEqual(try result("return-key")["outcome"] as? String, "denied", "\(variant): Return must select the default button, Cancel")
        XCTAssertEqual(try result("return-key")["recorded"] as? Bool, false, "\(variant): Return recorded consent")
        XCTAssertEqual(try result("allow-click")["outcome"] as? String, "allowed", "\(variant): a click on Allow")
        XCTAssertEqual(try result("allow-click")["recorded"] as? Bool, true, "\(variant): Allow was not recorded")
        let restart = try XCTUnwrap(row(results, "allow-click-restart", key: "decision"), "\(variant): the restart check")
        XCTAssertEqual(restart["decision"] as? String, "allowed", "\(variant): the allowed bundle was not remembered by a new gate")
        XCTAssertEqual(restart["alertShown"] as? Bool, false, "\(variant): the restarted gate asked about a remembered bundle")
        let fresh = try result("new-hash-cancel")
        XCTAssertEqual(fresh["outcome"] as? String, "denied", "\(variant): a new hash must ask again, and Cancel denies it")
        XCTAssertEqual(fresh["recorded"] as? Bool, false)
        for step in ["cancel-click", "return-key", "allow-click", "new-hash-cancel"] { XCTAssertEqual(try result(step)["alertDismissed"] as? Bool, true, "\(variant) \(step): the alert stayed up") }
    }

    func testTheRealAlertAsASheetAnsweredByRealClicksAndReturn() throws {
        guard appPath != nil else { throw XCTSkip("CANVAS_GUI_APP is not set; run scripts/test-canvas-gui-ui.sh") }
        try run(variant: "sheet")
    }
    func testTheRealAlertAsAnApplicationModalAlertAnsweredByRealClicksAndReturn() throws {
        guard appPath != nil else { throw XCTSkip("CANVAS_GUI_APP is not set; run scripts/test-canvas-gui-ui.sh") }
        try run(variant: "modal")
    }

    /// The canvas window and the isolated adapter on screen: a real click on the shell's Send comments button (the only thing that can mint
    /// a delivery intent: a script's click is not trusted and mints nothing), and a real click on the project's Save button while picking.
    func testTheCanvasWindowAndTheAdapterAnsweredByRealClicks() throws {
        guard let appPath, let root = ProcessInfo.processInfo.environment["CANVAS_GUI_ROOT"] else { throw XCTSkip("CANVAS_GUI_APP and CANVAS_GUI_ROOT are not set; run scripts/test-canvas-gui-ui.sh") }
        let results = "/tmp/canvas-gui-ui-\(getpid()).jsonl"
        try? FileManager.default.removeItem(atPath: results)
        let app = XCUIApplication(url: URL(fileURLWithPath: appPath))
        app.launchArguments = ["--gui-ui", results, "--root", root]
        app.launch(); app.activate()
        defer { app.terminate() }
        XCTAssertTrue(waitFor(timeout: 90) { self.row(results, "canvas-ready", key: "visible") != nil }, "the canvas window never came up. Results: \(rows(results))")
        let ready = try XCTUnwrap(row(results, "canvas-ready", key: "visible"))
        XCTAssertEqual(ready["visible"] as? Bool, true, "the canvas window is not visible"); XCTAssertEqual(ready["key"] as? Bool, true, "the canvas window is not key")
        XCTAssertEqual(ready["insideScreen"] as? Bool, true, "the canvas window is not inside the screen: \(ready["windowFrame"] ?? "?")")
        XCTAssertGreaterThanOrEqual(ready["windowsOnScreen"] as? Int ?? 0, 1, "the window server lists no window of the app")
        XCTAssertEqual(ready["scriptClickCommitted"] as? Bool, false, "a script's click on Send comments committed a feedback row")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = "canvas-window"; shot.lifetime = .keepAlways; add(shot)
        let send = app.buttons["Send comments"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 20), "Send comments is not in the window's accessibility tree")
        // At the default window size the comments panel is below the fold of the 300 pt sidebar: scroll it with the wheel, as a user does.
        let sidebar = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        for _ in 0..<10 where !send.isHittable { sidebar.scroll(byDeltaX: 0, deltaY: -300) }
        for _ in 0..<20 where !send.isHittable { sidebar.scroll(byDeltaX: 0, deltaY: 300) }
        XCTAssertTrue(send.isHittable, "Send comments cannot be brought into view: \(send.frame) in a window of \(app.windows.firstMatch.frame)")
        send.click()
        XCTAssertTrue(waitFor(timeout: 60) { self.row(results, "canvas-send", key: "committed") != nil }, "the click was never heard. Results: \(rows(results))")
        let sent = try XCTUnwrap(row(results, "canvas-send", key: "committed"))
        XCTAssertEqual(sent["committed"] as? Bool, true, "a real click on Send comments committed nothing")
        XCTAssertEqual(sent["feedbackSent"] as? Bool, true, "the committed event is not feedback.sent")
        XCTAssertEqual(sent["queuedRows"] as? Int, 1, "no queued outbox row"); XCTAssertEqual(sent["handoffs"] as? Int, 0, "a row was handed to an offline receiver")

        XCTAssertTrue(waitFor(timeout: 90) { self.row(results, "adapter-ready", key: "adapterFrame") != nil }, "the adapter never came up. Results: \(rows(results))")
        let adapter = try XCTUnwrap(row(results, "adapter-ready", key: "adapterFrame"))
        XCTAssertEqual(adapter["insideWindow"] as? Bool, true, "the adapter view is not inside the canvas window: \(adapter["adapterFrame"] ?? "?")")
        // The adapter's page does not appear in the accessibility tree, so the click is at the point the app reported for its Save button, measured from the window's top left.
        let point = try XCTUnwrap(adapter["savePoint"] as? [Double], "no click point for the project's Save button")
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let adapterShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); adapterShot.name = "adapter-window"; adapterShot.lifetime = .keepAlways; add(adapterShot)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0)).withOffset(CGVector(dx: point[0], dy: point[1])).click()
        XCTAssertTrue(waitFor(timeout: 60) { self.row(results, "adapter-pick", key: "picked") != nil }, "the pick was never heard. Results: \(rows(results))")
        XCTAssertEqual(try XCTUnwrap(row(results, "adapter-pick", key: "picked"))["picked"] as? String, "save", "a real click on the project's Save button did not pick it")
    }
}
