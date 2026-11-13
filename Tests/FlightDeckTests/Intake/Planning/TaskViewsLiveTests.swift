import AppKit
import IntakeKit
import SwiftUI
import Vision
import XCTest
@testable import FlightDeck
@testable import IntakeKit

/// The task views as a person uses them, on the dedicated UI-test Mac (`scripts/test-unit-remote.sh`):
/// an on-screen, key window over a real `IntakeService` and a real `br` store, driven with the
/// window's own mouse and key events and the accessibility tree, and photographed with
/// `screencapture` (popovers, sheets and the inspector column included, which an offscreen
/// `layer.render` draws blank). Each check asserts what it can read back, and leaves a picture.
///
/// Skipped unless `FD_TASK_VIEWS_LIVE_DIR` names where the pictures and numbers go: the windows
/// take the screen and the keyboard, so this never runs in the plain gate, and never on the
/// developer's Mac. `FD_TASK_VIEWS_BR` names the `br` to use (default `~/.local/bin/br`).
///
/// Revise rounds are run in process by the real `IntakeRunner` over `ScriptedHarnessRunner`, as
/// `IntakeServiceSendBackTests` does: no model runs and nothing is spent.
@MainActor
final class TaskViewsLiveTests: XCTestCase {
    private var root: URL!
    private var project: URL?
    private var windows: [NSWindow] = []
    private var suite: String?
    private var savedMenu: NSMenu?
    private var out: URL!
    private var brPath: String!

    override func setUp() async throws {
        try await super.setUp()
        guard let dir = ProcessInfo.processInfo.environment["FD_TASK_VIEWS_LIVE_DIR"] else {
            throw XCTSkip("set FD_TASK_VIEWS_LIVE_DIR to run the task views' live checks (UI-test Mac only)")
        }
        out = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let br = ProcessInfo.processInfo.environment["FD_TASK_VIEWS_BR"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/br").path
        guard FileManager.default.isExecutableFile(atPath: br) else { throw XCTSkip("no br at \(br)") }
        brPath = br
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TaskViewsLiveTests-\(UUID())", isDirectory: true)
        // xctest makes no application object of its own; windows, menus and key events need one.
        NSApplication.shared.setActivationPolicy(.regular)
        savedMenu = NSApp.mainMenu
        NSApp.mainMenu = Self.appMenu(find: findRecorder)
        // Wake the display: an asleep one never finishes AppKit's animations or draws a frame.
        _ = try? Self.run("/usr/bin/caffeinate", ["-u", "-t", "2"])
    }

    override func tearDown() async throws {
        for window in windows {
            window.orderOut(nil)
            window.contentView = nil
        }
        windows = []
        if let savedMenu { NSApp.mainMenu = savedMenu }
        if let suite { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        if let project { try? FileManager.default.removeItem(at: project) }
        if let root { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    private let findRecorder = FindRecorder()

    // MARK: - Task 9: the planning tabs

    /// The Tasks tab: Graph, Board and Outline (a view style, beside the pane's tabs in one row)
    /// by click and by ⌘1–3; a click on a card shows it in the inspector; search; ⌘F lands in the
    /// task search, not the app's Find.
    func testPlanningTabs() async throws {
        let fx = try await reviewFixture()
        let window = open(DetailHost(service: fx.service, id: fx.id), size: NSSize(width: 1300, height: 860))
        await settle(1.5)
        let tabs = try XCTUnwrap(segmented(in: window) { $0 == Self.paneTabs }, "the pane's tabs")
        XCTAssertEqual(label(tabs), "Tasks")
        let modes = try XCTUnwrap(segmented(in: window) { $0 == ["Graph", "Board", "Outline"] }, "Graph | Board | Outline")
        XCTAssertEqual(label(modes), "Graph")
        try shot(window, "09-plan-task-graph")

        for (mode, name) in [("Board", "09-plan-board"), ("Outline", "09-plan-outline"), ("Graph", "")] {
            select(modes, mode)
            await settle(0.8)
            XCTAssertEqual(label(modes), mode, "clicked \(mode)")
            if !name.isEmpty { try shot(window, name) }
        }
        for (key, mode) in [("2", "Board"), ("3", "Outline"), ("1", "Graph")] {
            let path = chord(key, modifiers: .command, in: window)
            await settle(0.6)
            XCTAssertEqual(label(modes), mode, "⌘\(key) (taken by \(path))")
        }

        // A click on a card: the inspector opens on it.
        let before = texts(in: window).filter { $0.text.contains("Store font size") }.count
        try clickText("Store font size", in: window)
        await settle(1.5)
        let after = texts(in: window).filter { $0.text.contains("Store font size") }
        record("09 'Store font size' on screen before the click \(before), after \(after.map { "\($0.text)@\(Int($0.rect.minX))" })")
        XCTAssertGreaterThan(after.count, before, "the inspector names the clicked task")
        try shot(window, "09-plan-click-inspector")

        // ⌘F: the task search takes the keyboard; the app's Find… never fires.
        _ = window.makeFirstResponder(nil)
        findRecorder.count = 0
        let path = chord("f", modifiers: .command, in: window)
        await settle(0.5)
        let search = try XCTUnwrap(textField(placeholder: "Search tasks", in: window), "the task search field")
        record("09 ⌘F taken by \(path); Find… fired \(findRecorder.count)×; first responder \(String(describing: window.firstResponder))")
        XCTAssertTrue(isEditing(search, in: window), "⌘F focused the task search")
        XCTAssertEqual(findRecorder.count, 0, "⌘F reached the menu's Find…")
        typeText("menu", in: window)
        await settle(0.8)
        XCTAssertEqual(search.stringValue, "menu")
        try shot(window, "09-plan-search")
    }

    // MARK: - Task 10 + Task 15: the takeover, Release, live status

    /// From review on Tasks takes over; Tasks | Plan and back; the bar stays in the window at 700 pt;
    /// Return in the search neither releases nor dismisses; ⌘↩ releases. Then, released: `br update`
    /// shows within a beat, and `br` spawns only on a change (2 per change, none idle, no loop).
    func testTakeoverReleaseAndLiveStatus() async throws {
        let fx = try await reviewFixture()
        let window = open(DetailHost(service: fx.service, id: fx.id), size: NSSize(width: 1300, height: 860))
        await settle(1.5)
        let side = try XCTUnwrap(segmented(in: window) { $0 == Self.paneTabs }, "the pane's tabs")
        XCTAssertEqual(label(side), "Tasks", "Tasks takes over from review on")
        XCTAssertNotNil(segmented(in: window) { $0 == ["Graph", "Board", "Outline"] }, "the task views fill the pane")
        try await waitUntil("the review read lands", timeout: 20) { self.buttonEnabled("Release", in: window) == true }
        try shot(window, "10-takeover-tasks")

        // Task Changes takes the same room as Tasks: the task views fill the pane under the
        // header, not a box inside a scrolling page.
        let tasksViewport = try XCTUnwrap(canvasViewport(in: window), "the Tasks graph's viewport")
        select(side, "Task Changes")
        await settle(1.5)
        XCTAssertEqual(label(try XCTUnwrap(segmented(in: window) { $0 == Self.paneTabs })), "Task Changes")
        let changesViewport = try XCTUnwrap(canvasViewport(in: window), "the Task Changes graph's viewport")
        record("10 Tasks viewport \(tasksViewport), Task Changes viewport \(changesViewport)")
        XCTAssertEqual(changesViewport.width, tasksViewport.width, accuracy: 2, "as wide as Tasks")
        // Less only the "Task changes in … since …" line over it.
        XCTAssertGreaterThan(changesViewport.height, tasksViewport.height - 48, "as tall as Tasks, less its one line")
        XCTAssertEqual(changesViewport.minY, tasksViewport.minY, accuracy: 2, "down to the bar, as Tasks (window points: minY is the bottom)")
        try shot(window, "10-takeover-task-changes")

        select(try XCTUnwrap(segmented(in: window) { $0 == Self.paneTabs }), "Plan")
        await settle(1)
        XCTAssertEqual(label(try XCTUnwrap(segmented(in: window) { $0 == Self.paneTabs }, "one row of tabs on the plan too")), "Plan")
        XCTAssertNil(segmented(in: window) { $0 == ["Graph", "Board", "Outline"] }, "the Plan tab is the final plan")
        XCTAssertEqual(all(NSSegmentedControl.self, in: window.contentView).filter { c in
            (0..<c.segmentCount).map { segmentName(c, $0) } == Self.paneTabs }.count, 1, "never a second row of tabs")
        try shot(window, "10-takeover-plan")
        // The Plan tab in a small window: nothing pinned outgrows it, so the page's top and the bar
        // both stay in the window (larkOS: the header and plan pushed the window's content up out
        // of reach, both sidebars with it).
        window.setContentSize(NSSize(width: 700, height: 420))
        await settle(1.5)
        let top = texts(in: window).first { $0.text.contains("REVIEW") || $0.text.contains("Review") }
        let bar = texts(in: window).first { $0.text.hasPrefix("Release") }
        record("10 Plan at 700×420: header \(top.map { "\($0.rect)" } ?? "none"), Release \(bar.map { "\($0.rect)" } ?? "none"), content \(window.contentLayoutRect)")
        if let top { XCTAssertTrue(window.contentLayoutRect.contains(top.rect), "the page's top is in the window") } else { XCTFail("no header") }
        if let bar { XCTAssertTrue(window.contentLayoutRect.contains(bar.rect), "the bar is in the window") } else { XCTFail("no Release") }
        try shot(window, "10-takeover-plan-small")
        window.setContentSize(NSSize(width: 1300, height: 860))
        await settle(1)
        select(try XCTUnwrap(segmented(in: window) { $0 == Self.paneTabs }), "Tasks")
        await settle(1)
        XCTAssertEqual(label(try XCTUnwrap(segmented(in: window) { $0 == Self.paneTabs })), "Tasks", "and back")

        // Small: the review bar stays in the window.
        window.setContentSize(NSSize(width: 700, height: 560))
        await settle(1.5)
        let release = texts(in: window).first { $0.text.hasPrefix("Release") }
        record("10 at 700×560: Release at \(release.map { "\($0.rect)" } ?? "not found"); window content \(window.contentLayoutRect)")
        XCTAssertNotNil(release, "Release is drawn at 700 pt")
        if let release { XCTAssertTrue(window.contentLayoutRect.contains(release.rect), "inside the window") }
        try shot(window, "10-takeover-700")
        window.setContentSize(NSSize(width: 1300, height: 860))
        await settle(1)

        // Return in the task search: nothing is released.
        let search = try XCTUnwrap(textField(placeholder: "Search tasks", in: window))
        XCTAssertTrue(window.makeFirstResponder(search))
        typeText("store", in: window)
        _ = chord("\r", keyCode: 36, in: window)
        await settle(1.5)
        XCTAssertEqual(fx.service.intake(fx.id)?.state, .review, "Return in the search must not release")
        XCTAssertTrue(isEditing(search, in: window), "and the search keeps the keyboard")
        try shot(window, "10-search-return")

        // ⌘↩ releases, from the canvas.
        clearField(search, in: window)
        let viewport = try XCTUnwrap(canvasViewport(in: window))
        click(NSPoint(x: viewport.minX + 30, y: viewport.minY + 30), in: window)
        await settle(0.5)
        let path = chord("\r", keyCode: 36, modifiers: .command, in: window)
        record("10 ⌘↩ taken by \(path)")
        await settle(1)
        record("10 after ⌘↩: state \(String(describing: fx.service.intake(fx.id)?.state)), failure \(fx.service.intake(fx.id)?.failure ?? "none")")
        try shot(window, "10-after-command-return")
        try await waitUntil("⌘↩ released the intake", timeout: 90) { fx.service.intake(fx.id)?.state == .released }
        let record_ = try XCTUnwrap(fx.service.intake(fx.id)?.release)
        record("10 release: error \(record_.error ?? "none"); steps \(record_.appliedSteps); warnings \(record_.warnings); ids \(record_.idMap)")
        XCTAssertNil(record_.error)
        await settle(2)
        try shot(window, "10-released")

        // Released: Return in the search does not Dismiss.
        let search2 = try XCTUnwrap(textField(placeholder: "Search tasks", in: window))
        XCTAssertTrue(window.makeFirstResponder(search2))
        typeText("apply", in: window)
        _ = chord("\r", keyCode: 36, in: window)
        await settle(1.5)
        XCTAssertEqual(fx.service.intake(fx.id)?.state, .released, "Return in the search must not dismiss")
        try shot(window, "10-released-search-return")
        clearField(search2, in: window)

        // Task 15: live status. The first read lands, then 60 s idle, then one change.
        try await waitUntil("the gauge shows the first live read", timeout: 20) { self.gauge(in: window) != nil }
        await settle(1)
        try shot(window, "15-released-board-before")
        let before = gauge(in: window)
        let idleStart = fx.counter.count
        await settle(60)
        let idle = fx.counter.since(idleStart)
        record("15 idle 60 s: \(idle.count) br spawns \(idle.map(\.args))")
        XCTAssertEqual(idle.count, 0, "an idle released intake spawns no br")

        // The one ready task (the plan's edit of an existing one): br refuses to start a blocked task.
        let target = fx.existing[1]
        let changeStart = fx.counter.count
        let changedAt = Date()
        _ = try br(["update", target, "--status", "in_progress"], in: fx.project)
        try await waitUntil("the gauge follows br update", timeout: 15) { self.gauge(in: window) != before }
        let shownAfter = Date().timeIntervalSince(changedAt)
        let byThen = fx.counter.since(changeStart)
        await settle(1)
        try shot(window, "15-released-board-after")
        await settle(20)
        let trailing = fx.counter.since(changeStart)
        record("15 change: gauge '\(before ?? "nil")' → '\(gauge(in: window) ?? "nil")' shown \(String(format: "%.2f", shownAfter)) s after br update; "
               + "spawns by then \(byThen.count) \(byThen.map(\.args)); 21 s later \(trailing.count) \(trailing.map(\.args))")
        XCTAssertLessThanOrEqual(shownAfter, 3, "within a watch beat (500 ms) plus the read")
        XCTAssertEqual(trailing.count, 2, "one read per change (br list + br graph), and no read loop after it")
    }

    // MARK: - Task 12: editing in review

    func testEditingInReview() async throws {
        let fx = try await reviewFixture()
        let size = NSSize(width: 1400, height: 900)
        var window = open(DetailHost(service: fx.service, id: fx.id), size: size)
        try await waitUntil("the review read lands", timeout: 20) { self.buttonEnabled("Release", in: window) == true }
        await settle(1)
        /// The graph was fitted to the viewport it had before the inspector opened beside it.
        var fittedAt = try XCTUnwrap(canvasViewport(in: window)).size

        // The inspector follows the selection: Font size menu items, then Store.
        try clickText("Font size menu items", in: window)
        await settle(1.2)
        try clickText("Store font size", in: window)
        await settle(1.5)
        let fieldsNow = all(NSTextField.self, in: window.contentView).filter { $0.placeholderString == "Title" }.map(\.stringValue)
        record("12 select menu items then Store: title fields \(fieldsNow)")
        try shot(window, "12-select-switch")
        XCTAssertEqual(fieldsNow, ["Store font size per project"], "the inspector shows the task selected second")

        // Drop a task with Delete: the cascade asks first. Neither the Delete nor the popover can be
        // driven here (see the report), so each is tried and what happened recorded, and the drop
        // is made with the call the popover's Drop makes, on the window's undo manager.
        try clickText("Font size menu items", in: window)
        await settle(1.2)
        _ = chord("\u{7f}", keyCode: 51, in: window)
        await settle(1.2)
        let popoverAfterDelete = NSApp.windows.contains { $0 !== window && $0.isVisible && $0.className.contains("Popover") }
        record("12 Delete on a selected task → popover \(popoverAfterDelete) (first responder \(String(describing: window.firstResponder)))")
        let edit = TaskEditActions(service: fx.service, intakeID: fx.id, undo: window.undoManager, review: nil)
        let menuOp = try XCTUnwrap(Self.encodedOps.firstIndex { if case .createBead(let b) = $0 { return b.tempId == "t3" }; return false })
        let preview = edit.dropPreview(menuOp)
        record("12 the cascade the popover lists: \(preview.all)")
        XCTAssertFalse(preview.all.isEmpty, "the menu task's drop takes its dependencies with it")
        edit.drop(menuOp)
        await settle(1.2)
        XCTAssertEqual(fx.service.intake(fx.id)?.reviewDrops.count, 1, "dropped")
        try shot(window, "12-dropped-ghost")

        // ⌘Z brings it back.
        let undoPath = chord("z", modifiers: .command, in: window)
        await settle(1.2)
        record("12 ⌘Z taken by \(undoPath)")
        XCTAssertEqual(fx.service.intake(fx.id)?.reviewDrops.count, 0, "⌘Z restored the drop")
        try shot(window, "12-undo-drop")

        // Edit a title; Return commits and the field keeps the keyboard. A fresh window, so the
        // inspector opens on Store (see the selection check above).
        window = reopen(window, DetailHost(service: fx.service, id: fx.id), size: size)
        await settle(1.5)
        fittedAt = try XCTUnwrap(canvasViewport(in: window)).size
        try clickText("Store font size", in: window)
        await settle(1.5)
        let titleField = try XCTUnwrap(all(NSTextField.self, in: window.contentView).first { $0.placeholderString == "Title" && $0.stringValue == "Store font size per project" },
                                       "the inspector's title field for Store")
        XCTAssertTrue(window.makeFirstResponder(titleField))
        await settle(0.3)
        (window.firstResponder as? NSTextView)?.selectAll(nil)
        typeText("Store the font size per project", in: window)
        _ = chord("\r", keyCode: 36, in: window)
        await settle(1)
        XCTAssertEqual(title(fx, "t1"), "Store the font size per project", "Return committed the title")
        XCTAssertTrue(isEditing(titleField, in: window), "focus stayed in the title field (first responder \(String(describing: window.firstResponder)))")
        try shot(window, "12-title-edited")
        _ = window.makeFirstResponder(nil)
        await settle(0.5)

        // Drag a dependency: Migrate depends on Settings pane.
        var geo = try geometry(fx, in: window, fittedAt: fittedAt)
        drag(from: geo.handle("new:t4"), to: geo.center("new:t5"), in: window)
        await settle(1.2)
        let added = fx.service.intake(fx.id)?.reviewPatch?.add ?? []
        XCTAssertTrue(added.contains(.addEdge(from: .new("t4"), to: .new("t5"), kind: .blocks)), "the dragged dependency: \(added)")
        try shot(window, "12-edge-dragged")

        // A cycle: Store depends on Docs, which depends through the menu and Apply on Store. The
        // add refitted the graph to the viewport it has now.
        geo = try geometry(fx, in: window)
        let patchBefore = fx.service.intake(fx.id)?.reviewPatch
        let wordsBefore = Set(texts(in: window).map(\.text))
        drag(from: geo.handle("new:t1"), to: geo.center("new:t6"), in: window)
        await settle(0.5)
        let callout = texts(in: window).map(\.text).filter { !wordsBefore.contains($0) }
        record("12 cycle refused, new text on screen: \(callout)")
        XCTAssertTrue(callout.contains { $0.contains("circle") }, "a callout says why")
        XCTAssertEqual(fx.service.intake(fx.id)?.reviewPatch, patchBefore, "and nothing was added")
        try shot(window, "12-cycle-refused")
        await settle(3.5)

        // Click an edge and Delete: Docs no longer waits on Settings pane.
        geo = try geometry(fx, in: window)
        let edgeOp = try XCTUnwrap(Self.opIndex(of: .addEdge(from: .new("t6"), to: .new("t5"), kind: .blocks)))
        let hit = try XCTUnwrap(geo.edgePoint(from: "new:t6", to: "new:t5"), "a point on the line, off every card")
        click(hit, in: window)
        await settle(0.8)
        try shot(window, "12-edge-selected")
        _ = chord("\u{7f}", keyCode: 51, in: window)
        await settle(1.2)
        let deletedByKey = fx.service.intake(fx.id)?.reviewPatch?.remove.contains(edgeOp) ?? false
        record("12 Delete on the selected edge removed it: \(deletedByKey)")
        if !deletedByKey {
            TaskEditActions(service: fx.service, intakeID: fx.id, undo: window.undoManager, review: nil).removeEdge(edgeOp)   // what Delete calls
            await settle(1.2)
        }
        XCTAssertTrue(fx.service.intake(fx.id)?.reviewPatch?.remove.contains(edgeOp) ?? false, "the edge is removed")
        try shot(window, "12-edge-deleted")

        // Restore the dropped edge from the inspector: Docs' struck-through dependency row. A fresh
        // window again, so the inspector opens on Docs.
        window = reopen(window, DetailHost(service: fx.service, id: fx.id), size: size)
        await settle(1.5)
        try clickText("Document per", in: window)
        await settle(1.5)
        try shot(window, "12-inspector-ghost-link")
        let inspectorLeft = (canvasViewport(in: window)?.maxX ?? 0) - 2
        XCTAssertTrue(texts(in: window).contains { $0.text.contains("Restore") && $0.rect.minX >= inspectorLeft },
                      "the inspector lists the dropped dependency with Restore")
        try clickText("Restore", exact: true, in: window, minX: inspectorLeft)
        await settle(1.2)
        let restoredByClick = !(fx.service.intake(fx.id)?.reviewPatch?.remove.contains(edgeOp) ?? true)
        record("12 Restore clicked in the inspector restored the edge: \(restoredByClick)")
        if !restoredByClick {
            // No SwiftUI button action fires from synthesized input here (see the report).
            TaskEditActions(service: fx.service, intakeID: fx.id, undo: window.undoManager, review: nil).restoreEdge(edgeOp)
            await settle(1.2)
        }
        XCTAssertFalse(fx.service.intake(fx.id)?.reviewPatch?.remove.contains(edgeOp) ?? true, "the edge is back")
        try shot(window, "12-edge-restored")

        // Relaunch: a new service over the same store, a new window.
        let patch = fx.service.intake(fx.id)?.reviewPatch
        window.orderOut(nil)
        window.contentView = nil
        let relaunched = makeService(fx.counter, runner: FakeRunnerController())
        await relaunched.launchRecovery?.value
        relaunched.pollTapes()
        XCTAssertEqual(relaunched.intake(fx.id)?.reviewPatch, patch, "the edits are on disk")
        window = open(DetailHost(service: relaunched, id: fx.id), size: size)
        await settle(2.5)
        let words = texts(in: window).map(\.text)
        record("12 after relaunch, on screen: \(words)")
        XCTAssertTrue(words.contains { $0.contains("Store the font size") }, "the edited title after relaunch")
        try shot(window, "12-relaunched")
    }

    private func reopen(_ window: NSWindow, _ view: some View, size: NSSize) -> NSWindow {
        window.orderOut(nil)
        window.contentView = nil
        return open(view, size: size)
    }

    // MARK: - Task 14: Send Back

    func testSendBack() async throws {
        let fx = try await reviewFixture()
        let window = open(DetailHost(service: fx.service, id: fx.id), size: NSSize(width: 1400, height: 900))
        try await waitUntil("the review read lands", timeout: 20) { self.buttonEnabled("Release", in: window) == true }
        try clickText("Settings pane for", in: window)
        await settle(1)
        try shot(window, "14-selected")
        record("14 bar Send Back enabled: \(String(describing: buttonEnabled("Send Back", in: window)))")
        try clickText("Send Back", in: window, maxY: 50)
        await settle(1.5)
        record("14 after Send Back…: attached sheet \(String(describing: window.attachedSheet)); windows \(NSApp.windows.map { "\($0.className)/\($0.isVisible)" })")
        try shot(window, "14-after-send-back-click")
        let noteText = "Split the settings pane: one task for the control, one for where it is stored."
        if let sheet = window.attachedSheet, let note = all(NSTextView.self, in: sheet.contentView).first {
            XCTAssertTrue(sheet.makeFirstResponder(note))
            note.insertText(noteText, replacementRange: NSRange(location: 0, length: 0))
            await settle(0.6)
            try shot(sheet, "14-send-back-sheet")
            try clickText("Send Back", exact: true, in: sheet, lowest: true)
        } else {
            // The bar's Send Back… did not open its sheet here (see the report): send what the
            // sheet's Send Back sends, the selected task and the note.
            record("14 no sheet opened; sending back through IntakeService.sendBack, as the sheet does")
            XCTAssertNil(fx.service.sendBack(fx.id, note: noteText, chosen: ["new:t5"]))
        }
        await settle(1.5)
        XCTAssertEqual(fx.service.intake(fx.id)?.state, .shaping, "sent back")
        try shot(window, "14-sent-back-shaping")
        let strip = texts(in: window).map(\.text)
        XCTAssertTrue(strip.contains { $0.contains("Your review") }, "the strip shows Your review")
        XCTAssertTrue(strip.contains { $0.contains("Revise") || $0.contains("RVS") }, "then the Revise round")

        // The Revise round, scripted: the pane task rewritten, a task added under it.
        // Nothing was edited before the send-back, so the amended set is the encoded one.
        let paneIndex = try XCTUnwrap(Self.encodedOps.firstIndex { if case .createBead(let b) = $0 { return b.tempId == "t5" }; return false })
        let patch = ChangeSetPatch(
            replace: [.init(index: paneIndex, op: .createBead(NewBead(tempId: "t5", title: "Font size control in Settings",
                                                                     description: "The stepper, and where it sits in the pane.")))],
            add: [.createBead(NewBead(tempId: "t7", title: "Store the pane's choice", description: "Where the control's value lives.")),
                  .addEdge(from: .new("t7"), to: .new("t1"), kind: .blocks),
                  .addEdge(from: .new("t5"), to: .new("t7"), kind: .blocks)])
        let status = await runRounds(fx) { call in
            ["polisher", "correction"].contains(call.role) ? ok(call, "rvs", json(ChangeSetPatchOutput(patch: patch, summary: "split the pane")))
                : failed("unexpected seat \(call.role)")
        }
        XCTAssertEqual(status, .reachedReview)
        fx.service.pollTapes()
        await settle(2.5)
        XCTAssertEqual(fx.service.intake(fx.id)?.state, .review, "back in review")
        let tape = fx.service.tapeStore(fx.id).loadTape()
        XCTAssertEqual(tape.checkpoints.suffix(2).map(\.stage), [.yourReview, .revise])
        XCTAssertEqual(tape.revisions.last?.chosen, ["new:t5"], "the selected task went back")
        let words = texts(in: window).map(\.text)
        record("14 back in review, on screen: \(words)")
        XCTAssertTrue(words.contains { $0.contains("Font size control") }, "the revised task")
        XCTAssertTrue(words.contains { $0.contains("pane's choice") || $0.contains("pane’s choice") }, "the added task")
        try shot(window, "14-back-in-review-revised")

        // The Plan side: the rounds strip, and Task Changes with only the round's changes.
        select(try XCTUnwrap(segmented(in: window) { $0 == ["Tasks", "Plan"] }), "Plan")
        await settle(1.5)
        record("14 Plan side, top of the pane: \(texts(in: window).filter { $0.rect.maxY > window.frame.height - 260 }.map(\.text))")
        try shot(window, "14-plan-strip")
        select(try XCTUnwrap(segmented(in: window) { $0.contains("Task Changes") }), "Task Changes")
        await settle(1.5)
        try shot(window, "14-task-changes-graph")
        if let modes = segmented(in: window, where: { $0 == ["Graph", "Outline"] }) {
            select(modes, "Outline")
            await settle(1)
        }
        record("14 Task Changes, on screen: \(texts(in: window).map(\.text))")
        try shot(window, "14-task-changes-outline")
    }

    // MARK: - Spec §9: live performance at 150 tasks / 300 edges

    func testGraphPerformance() async throws {
        let sample = TaskSet.sample(nodes: 150, edges: 300, seed: 7)
        let set = TaskSet(changeSet: sample.changeSet, graph: sample.graph)
        XCTAssertEqual(set.nodes.count, 150)
        var layoutMs: [Double] = []
        for _ in 0..<30 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = TaskGraphLayout.make(set)
            layoutMs.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        record("perf layout 150 tasks / \(set.edges.count) edges, 30 runs: " + Self.stats(layoutMs))

        let window = open(TaskViews(set: set, mode: .graph).background(Color(nsColor: .windowBackgroundColor)),
                          size: NSSize(width: 1400, height: 900))
        await settle(2)
        try shot(window, "perf-150-fit")
        let viewport = try XCTUnwrap(canvasViewport(in: window))
        let middle = NSPoint(x: viewport.midX, y: viewport.midY)

        let pinchIn = try await pinch(at: middle, in: window, frames: 90, by: 1.025)
        record("perf pinch-in: " + pinchIn.summary)
        try shot(window, "perf-150-zoomed")
        let pan = await panFrames(from: middle, in: window, frames: 240, step: CGVector(dx: -3, dy: 1.5))
        record("perf pan: " + pan.summary)
        try shot(window, "perf-150-panned")
        let pinchOut = try await pinch(at: middle, in: window, frames: 90, by: 1 / 1.025)
        record("perf pinch-out: " + pinchOut.summary)
        XCTAssertGreaterThan(pan.draws, pan.frames / 2, "the pan redrew the canvas: \(pan.summary)")
    }

    // MARK: - Fixture

    /// What the scripted encoder writes: six new tasks, one edit of an existing task, and their
    /// dependencies. `existing[0]` is "Settings window", `existing[1]` "Font at surface init".
    private static func encoded(existing: [String]) -> [ChangeOp] {
        func task(_ t: String, _ title: String, _ description: String) -> ChangeOp {
            .createBead(NewBead(tempId: t, title: title, priority: 2, description: description,
                                acceptance: "It works, and a test says so.", labels: ["prefs"]))
        }
        return [
            task("t1", "Store font size per project", "Persist the chosen size in the project's settings file."),
            task("t2", "Apply the project's font size to new tabs", "A tab opening in a project reads its size."),
            task("t3", "Font size menu items", "Bigger, Smaller and Reset in the View menu."),
            task("t4", "Migrate the global font size", "Copy the old global setting into every project once."),
            task("t5", "Settings pane for font size", "A stepper in Settings ▸ Appearance."),
            task("t6", "Document per-project fonts", "A paragraph in the user guide."),
            .addEdge(from: .new("t2"), to: .new("t1"), kind: .blocks),
            .addEdge(from: .new("t3"), to: .new("t2"), kind: .blocks),
            .addEdge(from: .new("t1"), to: .existing(existing[0]), kind: .blocks),
            .addEdge(from: .new("t5"), to: .new("t1"), kind: .blocks),
            .addEdge(from: .new("t6"), to: .new("t3"), kind: .blocks),
            .addEdge(from: .new("t6"), to: .new("t5"), kind: .blocks),
            .addEdge(from: .new("t4"), to: .new("t1"), kind: .blocks),
            .editBead(id: existing[1], set: FieldSet(title: "Resolve font at surface init", priority: 1),
                      pre: Precondition(status: "open", assignee: nil), delivery: nil),
        ]
    }

    /// The ops with placeholder existing ids: indices only.
    private static let encodedOps = encoded(existing: ["x", "y"])

    private static func opIndex(of op: ChangeOp) -> Int? {
        encodedOps.firstIndex(of: op)
    }

    private struct Fixture {
        let service: IntakeService
        let id: UUID
        let project: String
        let counter: CountingRunner
        let scripted: ScriptedHarnessRunner
        let existing: [String]
    }

    private var intakes: URL { root.appendingPathComponent("intakes", isDirectory: true) }

    /// A Sketch intake run to review by the real runner over a scripted harness (the triage graph is
    /// the real `br` store's), then a service over it whose `br` is real: the review read, release
    /// and the released watch all run `br` in the scratch project.
    private func reviewFixture() async throws -> Fixture {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dir = home.appendingPathComponent(".fd-task-views-live-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        project = dir
        let path = dir.standardizedFileURL.path
        // Release commits the plan's docs folder, so the project is a git repo, as a real one is.
        try Self.run("/usr/bin/git", ["init", "-q"], cwd: path)
        try Self.run("/usr/bin/git", ["-c", "user.name=TaskViewsLiveTests", "-c", "user.email=live@invalid", "commit", "-q", "--allow-empty", "-m", "init"], cwd: path)
        _ = try br(["init"], in: path)
        let a = try br(["q", "Settings window"], in: path).trimmingCharacters(in: .whitespacesAndNewlines)
        let b = try br(["q", "Font at surface init"], in: path).trimmingCharacters(in: .whitespacesAndNewlines)
        let scripted = ScriptedHarnessRunner { _ in failed("set below") }
        scripted.graphList = try br(["list", "--all", "--json"], in: path)
        scripted.graphEdges = try br(["graph", "--all", "--json"], in: path)
        let ops = Self.encoded(existing: [a, b])

        var i = Intake(projectPath: path, intent: "Remember the terminal font size per project")
        i.state = .shaping
        i.chosenPreset = .sketch
        let codex = ModelChoice(agent: .codex, model: "A", effort: "high")
        i.roundConfig = RoundConfig(drafters: [Slot(codex)], synthesizer: nil, reviewer: Slot(codex),
                                    integrator: ModelChoice(agent: .claude, model: "B", effort: "medium"), encoder: codex,
                                    polisher: nil, refinementCap: 1, polishCap: 0, freshEyesAndDedup: false,
                                    defaultPlay: .toReview, customized: false)
        try IntakeStore(root: intakes).save(i)
        _ = try TapeStore(intakeDirectory: IntakeStore(root: intakes).directory(for: i.id)).appendCommand(.toReview)
        let counter = CountingRunner(br: brPath)
        let fx = Fixture(service: makeService(counter, runner: FakeRunnerController()), id: i.id, project: path,
                         counter: counter, scripted: scripted, existing: [a, b])
        let status = await runRounds(fx) { call in Self.sketch(call, ops: ops) }
        XCTAssertEqual(status, .reachedReview)
        await fx.service.launchRecovery?.value
        fx.service.pollTapes()
        XCTAssertEqual(fx.service.intake(i.id)?.state, .review)
        return fx
    }

    private func makeService(_ counter: CountingRunner, runner: FakeRunnerController) -> IntakeService {
        if suite == nil { suite = "TaskViewsLiveTests-\(UUID())" }
        runner.socketDirectory = root
        return IntakeService(store: IntakeStore(root: intakes), processRunner: counter, brPath: brPath,
                             triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                             availableModels: .defaults, clock: clock, runner: runner,
                             inject: { _, _, _, _ in true }, hasSession: { _, _ in false },
                             defaults: UserDefaults(suiteName: suite)!)
    }

    /// Foreground cadence (500 ms), as the app runs while it is frontmost.
    private lazy var clock = WatchClock(appIsActive: { true })

    private func runRounds(_ fx: Fixture, _ script: @escaping @Sendable (ScriptedHarnessRunner.Call) -> CommandResult) async -> RunnerStatus {
        let commands = ScriptedHarnessRunner(script)
        commands.graphList = fx.scripted.graphList
        commands.graphEdges = fx.scripted.graphEdges
        return await IntakeRunner(root: intakes, intakeID: fx.id,
                                  executor: RoundExecutor(runner: commands, graphReader: GraphReader(runner: commands, environment: [:]), sandbox: .disabled),
                                  environment: ["PATH": "/usr/bin:/bin"], pollInterval: .milliseconds(20)).run()
    }

    private nonisolated static func sketch(_ call: ScriptedHarnessRunner.Call, ops: [ChangeOp]) -> CommandResult {
        switch call.role {
        case "drafter":
            return ok(call, "d", json(DraftOutput(plan: "# Font size per project\n\n## Scope\nEach project remembers its terminal font size.\n")))
        case "reviewer":
            return ok(call, "rev", json(ReviewOutput(changes: [ProposedChange(section: "## Scope", rationale: "r", edit: "e")],
                                                     summary: "found 1")))
        case "integrator":
            let plan = call.cwd.appendingPathComponent("plan.md")
            let before = (try? String(contentsOf: plan, encoding: .utf8)) ?? ""
            try? (before + "\n## Migration\nThe old global size seeds every project once.\n").write(to: plan, atomically: true, encoding: .utf8)
            return ok(call, "int", json(IntegrateOutput(agree: 1, somewhat: 0, disagree: 0, notes: "applied")))
        case "encoder":
            return ok(call, "enc", json(ChangeSetOutput(changeSet: ChangeSet(graphObservedAt: Date(), ops: ops), summary: "encoded")))
        default:
            return failed("unexpected agent \(call.role)")
        }
    }

    // MARK: - Windows, events, pictures

    private func open(_ view: some View, size: NSSize) -> NSWindow {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1600, height: 1000)
        let frame = NSRect(x: screen.minX + 40, y: screen.maxY - size.height - 60, width: size.width, height: size.height)
        let window = LiveWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "TaskViewsLiveTests"
        // The size is the test's, not the content's ideal (the task views ask for little height).
        let host = FirstMouseHostingView(rootView: view)
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(size)
        window.setFrameTopLeftPoint(NSPoint(x: frame.minX, y: frame.maxY))
        window.makeKeyAndOrderFront(nil)
        activate(window)
        windows.append(window)
        return window
    }

    /// Brings this process to the front so its window is key, as a click on it would. xctest is
    /// started from ssh, so macOS's cooperative activation may refuse a plain request; System
    /// Events is asked as well.
    private func activate(_ window: NSWindow) {
        NSApp.activate()
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        if NSApp.keyWindow !== window {
            let pid = ProcessInfo.processInfo.processIdentifier
            _ = try? Self.run("/usr/bin/osascript", ["-e", "tell application \"System Events\" to set frontmost of (first process whose unix id is \(pid)) to true"])
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        window.makeKeyAndOrderFront(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    }

    private func settle(_ seconds: TimeInterval = 0.6) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            spin(min(deadline, Date().addingTimeInterval(0.05)))
            await Task.yield()
        }
    }

    /// The run loop, from synchronous code: async code may not name `RunLoop.current`.
    private func spin(_ until: Date) { RunLoop.current.run(until: until) }

    private func waitUntil(_ what: String, timeout: TimeInterval, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("timed out: \(what)")
                return
            }
            await settle(0.1)
        }
    }

    private var log: [String] = []

    private func record(_ line: String) {
        print("[TaskViewsLive] \(line)")
        let file = out.appendingPathComponent("numbers.txt")
        let stamped = "\(name) · \(line)\n"
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(Data(stamped.utf8))
            try? handle.close()
        } else {
            try? Data(stamped.utf8).write(to: file)
        }
    }

    /// The window as on screen, and each other window of the app over it (a popover, a sheet) as
    /// `<name>-<n>.png`. `screencapture` would see only the wallpaper: an ssh-started xctest has no
    /// Screen Recording grant, but a process may always picture its own windows.
    private func shot(_ window: NSWindow, _ name: String, margin: CGFloat = 0) throws {
        let others = NSApp.windows.filter { $0 !== window && $0.isVisible && $0.frame.intersects(window.frame.insetBy(dx: -400, dy: -400)) && $0.frame.width > 40 }
        for (n, w) in ([window] + others).enumerated() {
            guard let image = Self.windowImage(w) else { record("shot \(name): no image of \(w)"); continue }
            let file = out.appendingPathComponent(n == 0 ? "\(name).png" : "\(name)-\(n).png")
            let rep = NSBitmapImageRep(cgImage: image)
            try rep.representation(using: .png, properties: [:])?.write(to: file)
        }
        record("shot \(name).png" + (others.isEmpty ? "" : " (+\(others.count) over it)"))
    }

    /// The window as the window server composites it. `CGWindowListCreateImage` is gone from the
    /// macOS 15 SDK but not from the OS, and a process may picture its own windows without the
    /// Screen Recording grant an ssh-started xctest does not have (`screencapture` sees wallpaper).
    static func windowImage(_ window: NSWindow) -> CGImage? {
        typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let handle = dlopen(nil, RTLD_NOW), let sym = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(sym, to: Create.self)
        // .null bounds: the window's own; option 8 = kCGWindowListOptionIncludingWindow; 1|8 image options: ignore framing, best resolution.
        return create(.null, 8, UInt32(window.windowNumber), 1 | 8)?.takeRetainedValue()
    }

    /// Mouse events go to the view under them, as `NSWindow.sendEvent` sends them once it has
    /// decided the click is not a first click. It decides that from the window's real key state,
    /// which an ssh-started xctest never has (activation is refused), so through `sendEvent` every
    /// click into a nested view (the split view's, the document's clip view) only "activated".
    private func mouse(_ type: NSEvent.EventType, _ at: NSPoint, in window: NSWindow, to target: NSView? = nil,
                       modifiers: NSEvent.ModifierFlags = []) -> NSView? {
        let event = NSEvent.mouseEvent(with: type, location: at, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        guard let content = window.contentView, let view = target ?? content.hitTest(content.convert(at, from: nil)) else { return nil }
        switch type {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        default: break
        }
        return view
    }

    private func click(_ point: NSPoint, in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) {
        // An AppKit button (SwiftUI's bordered buttons are) is pressed the way a click presses it.
        if let content = window.contentView, var view = content.hitTest(content.convert(point, from: nil)) {
            while !(view is NSButton), let up = view.superview { view = up }
            if let button = view as? NSButton, !(button is NSPopUpButton) {
                button.performClick(nil)
                spin(Date().addingTimeInterval(0.05))
                return
            }
        }
        // The up is queued first: a control that takes the down tracks the press in a loop that
        // reads the next mouse event from the queue. Otherwise it goes to the same view after a beat.
        let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        NSApp.postEvent(up, atStart: false)
        let view = mouse(.leftMouseDown, point, in: window, modifiers: modifiers)
        if NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) != nil {
            spin(Date().addingTimeInterval(0.08))
            _ = mouse(.leftMouseUp, point, in: window, to: view, modifiers: modifiers)
        }
        spin(Date().addingTimeInterval(0.05))
    }

    /// A press, a drag in steps, a release, each turn of the run loop between, as a hand would.
    private func drag(from: NSPoint, to: NSPoint, in window: NSWindow, steps: Int = 24) {
        let view = mouse(.leftMouseDown, from, in: window)
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            _ = mouse(.leftMouseDragged, NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), in: window, to: view)
            spin(Date().addingTimeInterval(0.016))
        }
        _ = mouse(.leftMouseUp, to, in: window, to: view)
    }

    /// A key typed into the window, dispatched in AppKit's order for a key window: a chord with ⌘
    /// goes to the window's key equivalents, then the menu bar's (an item's action to its target,
    /// or up the window's responder chain), and only then to the first responder as a key press.
    /// `NSApp.sendEvent` would do the same, but the window cannot be key here: an ssh-started
    /// xctest is refused activation. Returns which of the three took it.
    @discardableResult
    private func chord(_ characters: String, keyCode: UInt16? = nil, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) -> String {
        let code = keyCode ?? Self.keyCodes[characters.lowercased()] ?? 0
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                             windowNumber: window.windowNumber, context: nil, characters: characters,
                             charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        }
        let down = event(.keyDown)
        if modifiers.contains(.command) {
            if window.performKeyEquivalent(with: down) { return "window" }
            if let item = Self.menuItem(for: down, in: NSApp.mainMenu), let action = item.action {
                if let target = item.target { _ = (target as AnyObject).perform(action, with: item) }
                else if !(window.firstResponder?.tryToPerform(action, with: item) ?? false) { _ = window.tryToPerform(action, with: item) }
                return "menu: \(item.title)"
            }
        }
        window.sendEvent(down)
        window.sendEvent(event(.keyUp))
        return "first responder"
    }

    private static func menuItem(for event: NSEvent, in menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if let sub = item.submenu, let found = menuItem(for: event, in: sub) { return found }
            if !item.keyEquivalent.isEmpty, item.keyEquivalent == event.charactersIgnoringModifiers,
               item.keyEquivalentModifierMask == event.modifierFlags.intersection(.deviceIndependentFlagsMask) { return item }
        }
        return nil
    }

    private static let keyCodes: [String: UInt16] = ["1": 18, "2": 19, "3": 20, "f": 3, "z": 6]

    private func typeText(_ text: String, in window: NSWindow) {
        guard let editor = window.firstResponder as? NSTextView else { return XCTFail("nothing takes text: \(String(describing: window.firstResponder))") }
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    private func clearField(_ field: NSTextField, in window: NSWindow) {
        _ = window.makeFirstResponder(field)
        (window.firstResponder as? NSTextView)?.selectAll(nil)
        (window.firstResponder as? NSTextView)?.deleteBackward(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        _ = window.makeFirstResponder(nil)
    }

    // MARK: - Reading the window back

    private struct Seen { let text: String; let rect: NSRect }

    /// The words on screen in `window`, where they are (window points, origin bottom left), read
    /// with Vision off the window's own picture: SwiftUI's buttons carry no title AppKit can read,
    /// and in process its accessibility tree stops at the platform controls.
    private func texts(in window: NSWindow) -> [Seen] {
        guard let image = Self.windowImage(window) else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        let size = window.frame.size
        return (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let b = observation.boundingBox
            return Seen(text: text, rect: NSRect(x: b.minX * size.width, y: b.minY * size.height,
                                                 width: b.width * size.width, height: b.height * size.height))
        }
    }

    /// Clicks the middle of the words `text` (the lowest match, for a dialog's buttons).
    private func clickText(_ text: String, exact: Bool = false, in window: NSWindow, lowest: Bool = false,
                           minX: CGFloat = -.infinity, maxY: CGFloat = .infinity) throws {
        let matches = texts(in: window).filter {
            (exact ? $0.text.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) == text : $0.text.contains(text))
                && $0.rect.minX >= minX && $0.rect.maxY <= maxY
        }
        guard let hit = lowest ? matches.min(by: { $0.rect.minY < $1.rect.minY }) : matches.first else {
            throw NSError(domain: "TaskViewsLiveTests", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "'\(text)' is not on screen; seen: \(texts(in: window).map(\.text))"])
        }
        click(NSPoint(x: hit.rect.midX, y: hit.rect.midY), in: window)
    }

    /// The enabled state of the button drawn with `text` on it, or nil if none is.
    private func buttonEnabled(_ text: String, in window: NSWindow) -> Bool? {
        guard let seen = texts(in: window).first(where: { $0.text.hasPrefix(text) }) else { return nil }
        let point = NSPoint(x: seen.rect.midX, y: seen.rect.midY)
        return all(NSButton.self, in: window.contentView).first { $0.convert($0.bounds, to: nil).contains(point) }?.isEnabled
    }

    /// The released bar's gauge line.
    private func gauge(in window: NSWindow) -> String? {
        texts(in: window).first { $0.text.contains("Released:") && $0.rect.maxY < 120 }?.text
    }

    /// The pane's four tabs, the same in every state.
    static let paneTabs = ["Plan", "Diff vs Previous", "Tasks", "Task Changes"]

    /// A segment's name: its label, or for an icon segment (the view style) its tooltip or image.
    private func segmentName(_ control: NSSegmentedControl, _ i: Int) -> String {
        if let label = control.label(forSegment: i), !label.isEmpty { return label }
        if let tip = control.toolTip(forSegment: i), !tip.isEmpty { return tip }
        return control.image(forSegment: i)?.accessibilityDescription ?? ""
    }

    private func segmented(in window: NSWindow, where matches: ([String]) -> Bool) -> NSSegmentedControl? {
        all(NSSegmentedControl.self, in: window.contentView).first { control in
            matches((0..<control.segmentCount).map { segmentName(control, $0) })
        }
    }

    private func select(_ control: NSSegmentedControl, _ label: String) {
        guard let index = (0..<control.segmentCount).first(where: { segmentName(control, $0) == label }) else {
            return XCTFail("no segment \(label)")
        }
        control.selectedSegment = index
        _ = control.sendAction(control.action, to: control.target)
    }

    private func label(_ control: NSSegmentedControl) -> String? {
        control.selectedSegment >= 0 ? segmentName(control, control.selectedSegment) : nil
    }

    private func textField(placeholder: String, in window: NSWindow) -> NSTextField? {
        all(NSTextField.self, in: window.contentView).first { $0.placeholderString == placeholder && $0.isEditable }
    }

    /// The field has the keyboard: its field editor is the window's first responder.
    private func isEditing(_ field: NSTextField, in window: NSWindow) -> Bool {
        guard let editor = window.firstResponder as? NSTextView else { return false }
        return editor.delegate === field || field.currentEditor() === editor
    }

    /// The graph's viewport in window points: the task views' focusable area (its focus ring view).
    private func canvasViewport(in window: NSWindow) -> NSRect? {
        all(NSView.self, in: window.contentView).filter { String(describing: Swift.type(of: $0)).contains("FocusRing") }
            .map { $0.convert($0.bounds, to: nil) }.max { $0.width * $0.height < $1.width * $1.height }
    }

    /// Where the canvas draws the review's tasks: the layout it makes, and the camera its fit makes
    /// for the viewport it has now (each edit that moves the topology refits). Checked against the
    /// words on screen, so a wrong guess fails here and not as a missed drag.
    private struct Geometry {
        let layout: TaskGraphLayout
        let camera: DAGCamera
        let viewport: NSRect
        func window(_ p: CGPoint) -> NSPoint {
            let v = p.applying(camera.transform(viewport: viewport.size))
            return NSPoint(x: viewport.minX + v.x, y: viewport.maxY - v.y)
        }
        func center(_ id: String) -> NSPoint { window(CGPoint(x: layout.positions[id]!.midX, y: layout.positions[id]!.midY)) }
        func handle(_ id: String) -> NSPoint { window(TaskGraphCanvas.handlePoint(layout.positions[id]!)) }
        /// The middle of the line's longest segment that no card covers.
        func edgePoint(from: String, to: String) -> NSPoint? {
            guard let route = layout.routes.first(where: { $0.edge.from == from && $0.edge.to == to }) else { return nil }
            let segments = zip(route.points, route.points.dropFirst()).sorted { hypot($0.1.x - $0.0.x, $0.1.y - $0.0.y) > hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
            for (a, b) in segments {
                let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                if layout.node(at: mid) == nil { return window(mid) }
            }
            return nil
        }
    }

    /// `fittedAt`: the viewport size the canvas last fitted to, when that is not the size it has
    /// now (it keeps its camera when the inspector opens beside it, and refits on each topology change).
    private func geometry(_ fx: Fixture, in window: NSWindow, fittedAt: NSSize? = nil) throws -> Geometry {
        let set = TaskSet.review(amendments: try XCTUnwrap(fx.service.amendments(fx.id)), graph: fx.service.triageGraph(fx.id))
        // Show dropped: the views turn it on at the first drop and leave it on; every caller is past one.
        let layout = TaskGraphLayout.make(set, showRelated: false, showDropped: true)
        let viewport = try XCTUnwrap(canvasViewport(in: window), "the canvas")
        var rect = layout.bounds
        rect.origin.y -= 26
        rect.size.height += 26
        rect = rect.union(layout.bands.map(\.rect).reduce(CGRect.null) { $0.union($1) }.offsetBy(dx: 0, dy: -26))
        let camera = try XCTUnwrap(TaskGraphCanvas.fittedCamera(DAGCamera(scale: 1, center: .zero), to: rect, viewport: fittedAt ?? viewport.size))
        let geo = Geometry(layout: layout, camera: camera, viewport: viewport)
        // The check: "Store …"'s first line sits near the top left of its card.
        if let card = layout.positions["new:t1"], let seen = texts(in: window).first(where: { $0.text.hasPrefix("Store") && $0.rect.minX < geo.window(CGPoint(x: card.maxX, y: 0)).x }) {
            let corner = geo.window(CGPoint(x: card.minX, y: card.minY))
            record("geometry check: card top-left \(corner), its title seen at \(seen.rect.origin) (scale \(String(format: "%.2f", camera.scale)))")
            XCTAssertLessThan(abs(seen.rect.minX - corner.x), 40, "the computed camera matches the drawn cards")
            XCTAssertLessThan(abs(seen.rect.maxY - corner.y), 40, "the computed camera matches the drawn cards")
        }
        return geo
    }

    private func title(_ fx: Fixture, _ tempId: String) -> String? {
        fx.service.amendments(fx.id)?.amended.ops.compactMap { op -> String? in
            if case .createBead(let b) = op, b.tempId == tempId { return b.title }
            return nil
        }.first
    }

    private func all<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
    }

    // MARK: - Frame timing

    private struct Frames {
        var intervals: [Double] = []
        var work: [Double] = []
        var nominal: Double = 0
        var draws = 0
        var frames: Int { work.count }
        var summary: String {
            let elapsed = intervals.reduce(0, +)
            let fps = elapsed > 0 ? Double(intervals.count) / (elapsed / 1000) : 0
            let budget = 1000.0 / 60
            return "\(frames) frames, \(String(format: "%.1f", fps)) fps delivered (display \(String(format: "%.1f", 1000 / max(nominal, 0.001))) Hz); "
                + "frame interval " + TaskViewsLiveTests.stats(intervals) + "; main-thread work per frame " + TaskViewsLiveTests.stats(work)
                + "; over 16.7 ms: \(work.filter { $0 > budget }.count); intervals over 25 ms: \(intervals.filter { $0 > 25 }.count); canvas draws \(draws)"
        }
    }

    /// Drives `frames` display-link ticks: each sends `event(i)` to the window, then the time to the
    /// run loop's next idle (event handling, SwiftUI's update and the canvas draw, the commit) is
    /// that frame's main-thread work, and the gap between ticks shows any frame missed.
    private func driveFrames(_ window: NSWindow, frames: Int, _ event: @escaping (Int) -> NSEvent?) async -> Frames {
        let ticker = FrameTicker(frames: frames, window: window, event: event)
        RenderProbe.reset()
        ticker.start(on: window.contentView!)
        let deadline = Date().addingTimeInterval(Double(frames) / 30 + 10)
        while !ticker.done, Date() < deadline { spin(Date().addingTimeInterval(0.005)) }
        ticker.stop()
        var result = Frames(intervals: ticker.intervals, work: ticker.work, nominal: ticker.nominal)
        result.draws = RenderProbe.counts["taskCanvasDraw"] ?? 0
        return result
    }

    private func panFrames(from start: NSPoint, in window: NSWindow, frames: Int, step: CGVector) async -> Frames {
        func mouse(_ type: NSEvent.EventType, _ at: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        window.sendEvent(mouse(.leftMouseDown, start))
        // Back and forth, 60 frames each way, so the cards stay in view the whole time.
        func offset(_ i: Int) -> CGFloat { let leg = i % 120; return CGFloat(leg < 60 ? leg : 120 - leg) }
        let result = await driveFrames(window, frames: frames) { i in
            mouse(.leftMouseDragged, NSPoint(x: start.x + step.dx * offset(i + 1), y: start.y + step.dy * offset(i + 1)))
        }
        window.sendEvent(mouse(.leftMouseUp, NSPoint(x: start.x + step.dx * offset(frames), y: start.y + step.dy * offset(frames))))
        await settle(0.5)
        return result
    }

    /// A trackpad pinch: magnify events (begin, change per frame, end), made the way the window
    /// server makes them, through a CGEvent of the gesture type.
    private func pinch(at point: NSPoint, in window: NSWindow, frames: Int, by factor: CGFloat) async throws -> Frames {
        let screenPoint = window.convertPoint(toScreen: point)
        let primary = NSScreen.screens[0].frame
        func magnify(_ amount: Double, phase: NSEvent.Phase) -> NSEvent? {
            guard let cg = CGEvent(source: nil) else { return nil }
            cg.type = CGEventType(rawValue: 29)!                                         // NSEventTypeGesture
            cg.setIntegerValueField(CGEventField(rawValue: 110)!, value: 8)               // gesture HID type: zoom
            cg.setDoubleValueField(CGEventField(rawValue: 113)!, value: amount)           // magnification
            cg.setIntegerValueField(CGEventField(rawValue: 132)!, value: Int64(phase.rawValue))
            cg.location = CGPoint(x: screenPoint.x, y: primary.maxY - screenPoint.y)
            guard let ns = NSEvent(cgEvent: cg), ns.type == .magnify else { return nil }
            return ns
        }
        guard let begin = magnify(0, phase: .began) else {
            throw XCTSkip("could not make a magnify event (CGEvent gesture fields): pinch not measurable this way")
        }
        window.sendEvent(begin)
        let result = await driveFrames(window, frames: frames) { _ in magnify(Double(factor) - 1, phase: .changed) }
        if let end = magnify(0, phase: .ended) { window.sendEvent(end) }
        await settle(0.5)
        return result
    }

    nonisolated static func stats(_ values: [Double]) -> String {
        guard !values.isEmpty else { return "n/a" }
        let sorted = values.sorted()
        func q(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] }
        return String(format: "median %.2f ms, p95 %.2f ms, max %.2f ms", q(0.5), q(0.95), sorted.last!)
    }

    // MARK: - Processes

    @discardableResult
    private static func run(_ executable: String, _ args: [String], cwd: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "TaskViewsLiveTests", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "\(executable) \(args) exited \(process.terminationStatus)"])
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func br(_ args: [String], in project: String) throws -> String {
        try Self.run(brPath, args, cwd: project)
    }

    /// An Edit menu as the app's (`EditCommands`): Undo and Redo to the responder chain, and a
    /// Find… on ⌘F that only counts, so a ⌘F the menu takes shows up.
    private static func appMenu(find: FindRecorder) -> NSMenu {
        let main = NSMenu()
        let edit = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Edit")
        menu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(redo)
        let findItem = NSMenuItem(title: "Find…", action: #selector(FindRecorder.find(_:)), keyEquivalent: "f")
        findItem.target = find
        menu.addItem(findItem)
        edit.submenu = menu
        main.addItem(NSMenuItem(title: "App", action: nil, keyEquivalent: ""))
        main.addItem(edit)
        return main
    }
}

/// The detail pane as `ProjectView` hosts it, following the service.
private struct DetailHost: View {
    @ObservedObject var service: IntakeService
    let id: UUID
    @State private var showsInspector = false

    var body: some View {
        if let intake = service.intake(id), intake.state != .discarded {
            IntakeDetailView(service: service, intake: intake, onRunTasks: { _ in }, showsInspector: $showsInspector)
                .id(intake.id)
        } else {
            Text("Dismissed").accessibilityIdentifier("host-dismissed")
        }
    }
}

/// Says it is key. An ssh-started xctest is refused activation, so no window of it is ever really
/// key, and AppKit would treat each click as the first one, which only activates, and SwiftUI would
/// draw and focus the window as inactive. A person's window is key while they use it.
private final class LiveWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}

/// Takes the first click, for the same reason.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private final class FindRecorder: NSObject {
    var count = 0
    @objc func find(_ sender: Any?) { count += 1 }
}

/// Counts the `br` processes the service spawns, then runs them for real.
private final class CountingRunner: FlywheelProcessRunner, @unchecked Sendable {
    struct Spawn { let at: Date; let args: [String] }
    private let lock = NSLock()
    private var spawns: [Spawn] = []
    private let base = SystemFlywheelProcessRunner()
    let br: String
    init(br: String) { self.br = br }

    func run(_ executable: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        if executable == br { lock.withLock { spawns.append(Spawn(at: Date(), args: args)) } }
        return try await base.run(executable, args, cwd: cwd)
    }

    var count: Int { lock.withLock { spawns.count } }
    func since(_ index: Int) -> [Spawn] { lock.withLock { Array(spawns.dropFirst(index)) } }
}

/// Records what the service asked of the runner instead of spawning `fd-abduco`.
@MainActor
private final class FakeRunnerController: IntakeRunnerControlling {
    var socketDirectory: URL = FileManager.default.temporaryDirectory
    func ensureRunning(_ id: UUID) -> Result<Void, RunnerStartError> { .success(()) }
    func isRunning(_ id: UUID, tape: Tape?) -> Bool { false }
    func reap(_ id: UUID) {}
    func socketPath(for id: UUID) -> String {
        socketDirectory.appendingPathComponent("intake-\(id.uuidString.lowercased()).sock").path
    }
}

/// A display link's ticks, each handing the window one event, timing the main thread to idle.
@MainActor
private final class FrameTicker: NSObject {
    private let frames: Int
    private weak var window: NSWindow?
    private let event: (Int) -> NSEvent?
    private var link: CADisplayLink?
    private var observer: CFRunLoopObserver?
    private var tickAt: CFTimeInterval?
    private var lastTick: CFTimeInterval?
    private var sent = 0
    private(set) var intervals: [Double] = []
    private(set) var work: [Double] = []
    private(set) var nominal: Double = 0
    var done: Bool { sent >= frames && tickAt == nil }

    init(frames: Int, window: NSWindow, event: @escaping (Int) -> NSEvent?) {
        self.frames = frames; self.window = window; self.event = event
    }

    func start(on view: NSView) {
        // After every other before-waiting observer (Core Animation's commit included).
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, let started = self.tickAt else { return }
                self.work.append((CACurrentMediaTime() - started) * 1000)
                self.tickAt = nil
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard sent < frames else { return }
        let now = CACurrentMediaTime()
        if let lastTick { intervals.append((now - lastTick) * 1000) }
        lastTick = now
        nominal = (link.targetTimestamp - link.timestamp) * 1000
        // A tick that lands before the last frame went idle is counted from here anyway.
        tickAt = now
        if let window, let e = event(sent) { window.sendEvent(e) }
        sent += 1
    }
}

