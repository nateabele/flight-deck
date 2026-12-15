import AppKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// A double click on the sheet's own Send, as mouse events through a window that is really up: the
/// first click finds changed files and lists them again, and the second must not send that new list.
/// `BugReportPressTests` holds the same rule at the model, and no test without a window can get a click
/// as far as the button.
///
/// The window is ordered in, off the screen, and only on the UI-test Mac (`FD_LIVE_WINDOWS`, which
/// `test-unit-remote.sh` sets). The collector is the real one, over a folder of its own, and the sender
/// is a stub.
@MainActor
final class BugReportSendClickLiveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("bug-report-click-\(UUID().uuidString)").resolvingSymlinksInPath()
    private let sender = FakeBugReportSender()
    private var window: LiveWindow!
    private var model: BugReportSheetModel!

    /// Between the two clicks: a quick one, and the slowest that macOS still calls a double click.
    private var gaps: [TimeInterval] { [0.08, NSEvent.doubleClickInterval] }

    override func setUp() async throws {
        guard ProcessInfo.processInfo.environment["FD_LIVE_WINDOWS"] == "1" else {
            throw XCTSkip("opens a window, so it runs on the UI-test Mac only (FD_LIVE_WINDOWS=1)")
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        close()
        try? FileManager.default.removeItem(at: root)
    }

    func testADoubleClickOnSendAfterAFileWasEditedSendsNothing() async throws {
        for gap in gaps {
            let before = sender.sent.count
            try await open()
            try editAFile()
            click(1)
            XCTAssertEqual(model.note, "You changed the files, so this list is new. Look at it, then press Send.", "the first click reached Send")
            try await wait(gap)
            click(2)
            try await assertOnlyTheNextClickSends(after: before, gap)
            close()
        }
    }

    /// Try again and Send stand in one place, and the first turns into the second under the mouse.
    func testADoubleClickOnTryAgainDoesNotPressTheSendThatReplacesIt() async throws {
        for gap in gaps {
            sender.errors = [.idUnusable]
            let before = sender.sent.count
            try await open()
            click(1)
            let failed = await reached { self.model.canTryAgain }
            XCTAssertTrue(failed, "the click reached Send, and Try again is there to be pressed")
            // Drawn, too: the button takes no click until the window shows it enabled.
            try await wait(0.3)
            XCTAssertEqual(sender.sent.count, before + 1)
            click(1)
            XCTAssertEqual(model.phase, .collecting, "the first click reached Try again")
            try await wait(gap)
            click(2)
            try await assertOnlyTheNextClickSends(after: before + 1, gap)
            close()
        }
    }

    /// Nothing went with the double click. One click on the same point, once the list could be read, sends
    /// it: without that, a click that missed the button would pass for a sheet that refused it.
    private func assertOnlyTheNextClickSends(after before: Int, _ gap: TimeInterval, line: UInt = #line) async throws {
        let isReady = await reached { self.model.phase == .ready }
        XCTAssertTrue(isReady, "\(gap) s", line: line)
        XCTAssertEqual(sender.sent.count, before, "\(gap) s: the double click sent it", line: line)
        try await wait(1.5)
        XCTAssertEqual(sender.sent.count, before, "\(gap) s: it went by itself", line: line)
        XCTAssertTrue(model.canSend, line: line)
        click(1)
        let sent = await reached { self.sender.sent.count > before }
        XCTAssertTrue(sent, "\(gap) s: one click, a second later, sends", line: line)
        try await wait(0.3)
        XCTAssertEqual(sender.sent.count, before + 1, "\(gap) s: once", line: line)
    }

    // MARK: The sheet

    private struct NoLog: BugReportLogReading {
        func read() async -> (lines: [Data], notes: [String]) { ([], []) }
    }

    /// Key without activating the test process. Stays where it is put, like `ParkedWindow`.
    private final class LiveWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var canBecomeKey: Bool { true }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private func open() async throws {
        let collector = BugReportCollector(
            places: .init(state: root.appendingPathComponent("state"), reports: root.appendingPathComponent("Bug Reports"), crashes: []),
            log: NoLog(), identity: .init(home: "/Users/nobody", login: "nobody", fullName: "No Body"), snapshot: { _ in BugReportSnapshot(live: Data("{}".utf8)) })
        model = BugReportSheetModel(draft: BugReportDraft(kind: .bug, area: .tabs, title: "A tab came back", description: "I closed it."),
                                    record: UUID(), conversation: nil, collector: collector, sender: sender, onAnswer: { _ in }, onClose: {})
        // Held to the bottom, so the buttons stay under the mouse whatever the sheet says above them.
        let size = NSSize(width: 460, height: 900)
        let host = NSHostingView(rootView: BugReportSheet(model: model).frame(width: size.width, height: size.height, alignment: .bottom))
        window = LiveWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: 0), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.orderFrontRegardless()
        window.becomeKey()
        let canSend = await reached(20) { self.model.canSend }
        XCTAssertTrue(canSend)
        try await wait(0.1)
    }

    private func close() {
        model?.putAway()
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil; model = nil
        // The next sheet's folder is then the only one.
        try? FileManager.default.removeItem(at: root.appendingPathComponent("Bug Reports"))
    }

    /// As in a text editor opened from "Show files".
    private func editAFile() throws {
        let file = try XCTUnwrap(FileManager.default.enumerator(at: root.appendingPathComponent("Bug Reports"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.first { $0.lastPathComponent == "report.json" })
        try Data(#"{"edited":true}"#.utf8).write(to: file)
    }

    /// `count` is which click of a double click this is. The sheet's last button ends 16 points from its
    /// right and bottom edges, under either name.
    private func click(_ count: Int) {
        let point = NSPoint(x: 460 - 16 - 20, y: 16 + 10)
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
        }
        // A button that tracks the mouse takes the mouse-up off the queue. One that does not leaves it.
        NSApp.postEvent(event(.leftMouseUp), atStart: true)
        window.sendEvent(event(.leftMouseDown))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) { window.sendEvent(up) }
    }

    private func wait(_ seconds: TimeInterval) async throws { try await Task.sleep(for: .seconds(seconds)) }
}
