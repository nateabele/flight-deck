import AppKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// Toggling a project slides the rows below it instead of jumping them. Measured on the real
/// `SessionSidebar` in a parked window, because the motion is the table's: the model is already in
/// its final state the instant the toggle returns, so only on-screen row positions can tell a slide
/// from a jump.
@MainActor
final class SidebarDisclosureAnimationTests: XCTestCase {
    func testTogglingAProjectSlidesTheRowsBelowIt() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Reduce Motion is on")
        let store = SessionStore(provider: nil, persistence: SessionPersistenceTests.FakePersistence())
        store.intakeCollapseDefaults = nil
        let top = URL(fileURLWithPath: "/w/top", isDirectory: true)
        for _ in 0..<5 { store.newSession(in: top) }
        // Enough below to overflow the window: rows arriving in a full list are built late, and once
        // appeared in place with the rows below sliding through them.
        for i in 0..<9 { store.newSession(in: URL(fileURLWithPath: "/w/below\(i)", isDirectory: true)) }
        let project = try XCTUnwrap(store.repos.first { $0.url.lastPathComponent == "top" }).id
        XCTAssertEqual(store.repos.first?.id, project)

        let size = NSSize(width: 300, height: 420)
        let host = NSHostingView(rootView: SessionSidebar(store: store).frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        spin(0.5)
        let table = try XCTUnwrap(Self.table(in: host))
        XCTAssertEqual(table.numberOfRows, store.sidebarRows.count)

        for step in ["close", "open"] {
            // The first row of the project below, in view before, during and after.
            let index = try XCTUnwrap(store.sidebarRows.firstIndex { $0.projectID != project })
            let row = try XCTUnwrap(table.rowView(atRow: index, makeIfNecessary: false))
            let start = Self.y(row)
            let began = Date()
            SessionSidebar.toggleProject(project, in: store, table: table)
            let cost = Date().timeIntervalSince(began)
            XCTAssertEqual(table.numberOfRows, store.sidebarRows.count, "the table is final at once")

            var between = Set<CGFloat>()
            var closest = CGFloat.infinity
            let end = row.frame.minY
            while Date().timeIntervalSince(began) < 0.8 {
                spin(0.008)
                let now = Self.y(row)
                if abs(now - start) > 1, abs(now - end) > 1 { between.insert(now.rounded()) }
                // Rows under the header keep their spacing all the way: none appears in place.
                let ys = (1..<table.numberOfRows)
                    .compactMap { table.rowView(atRow: $0, makeIfNecessary: false) }.map(Self.y)
                for (upper, lower) in zip(ys, ys.dropFirst()) { closest = min(closest, lower - upper) }
            }
            print(String(format: "[disclosure] %@: %.0f -> %.0f, %d positions between, closest rows %.1f, cost %.1fms",
                         step, start, end, between.count, closest, cost * 1000))
            XCTAssertGreaterThan(abs(end - start), 60, "\(step): the row below did not move")
            XCTAssertGreaterThanOrEqual(between.count, 3, "\(step): the row jumped instead of sliding")
            XCTAssertGreaterThan(closest, 15, "\(step): rows overlapped during the slide")
            XCTAssertEqual(Self.y(row), end, accuracy: 0.5)
            table.enumerateAvailableRowViews { view, _ in XCTAssertNil(view.layer?.mask, "\(step): a mask was left behind") }
        }
    }

    /// The arrows slide the row they act on, so the two must name the same one.
    func testSelectedDisclosureRowIsTheOneTheArrowsToggle() throws {
        let store = SessionStore(provider: nil, persistence: SessionPersistenceTests.FakePersistence())
        store.intakeCollapseDefaults = nil
        let session = store.newSession(in: URL(fileURLWithPath: "/w/top", isDirectory: true)).id
        let project = try XCTUnwrap(store.repos.first).id
        store.selectedSessionID = session
        XCTAssertNil(store.selectedDisclosureRow)

        let intake = UUID()
        store.intakeGroupsOverride = { _ in [.init(intake: intake, sessions: [session])] }
        XCTAssertEqual(store.selectedDisclosureRow, .intake(intake, project: project))
        XCTAssertTrue(store.setSelectedIntakeCollapsed(true))
        XCTAssertTrue(store.isIntakeCollapsed(intake))

        store.intakeListSelectionOverrides = [:]
        store.selectProject(project)
        XCTAssertEqual(store.selectedDisclosureRow, .project(project))
        store.intakeListSelectionOverrides = [project: intake]
        XCTAssertEqual(store.selectedDisclosureRow, .intake(intake, project: project))
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Where the row is drawn now: the presentation layer while Core Animation moves it.
    private static func y(_ row: NSView) -> CGFloat {
        row.layer?.presentation()?.frame.minY ?? row.frame.minY
    }

    private static func table(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { table(in: $0) }.first
    }
}
