import AppKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// AppKit refuses to quit while a sheet is up: ⌘Q does nothing, and an Apple event times out. The sheets that
/// may stay up for as long as somebody likes must not hold the app. The brief card's is in
/// `BriefConfirmCardTests`.
@MainActor
final class SheetQuittingTests: XCTestCase {
    private let collector = FakeBugReportCollector(), sender = FakeBugReportSender()
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        for window in windows { window.contentView = nil; window.close() }
        try? FileManager.default.removeItem(at: collector.root)
    }

    private func hosted(_ view: some View) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 820, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.contentView?.layoutSubtreeIfNeeded()
        windows.append(window)
        return window
    }

    /// Quit with the question open, and the next launch asks it: a question nobody answered is no answer.
    func testQuittingAtTheWelcomeQuestionLeavesItToBeAskedAgain() {
        final class Saved: PreferencesPersisting {
            var stored: Preferences?
            func load() -> Preferences? { stored }
            func save(_ preferences: Preferences) { stored = preferences }
        }
        XCTAssertTrue(NSWindow().preventsApplicationTerminationWhenModal)
        let saved = Saved(), preferences = PreferencesStore(persistence: saved)
        FirstRun.offered(in: preferences)
        let window = hosted(FirstRunSheet { FirstRun.record($0, in: preferences) })
        XCTAssertFalse(window.preventsApplicationTerminationWhenModal)
        window.close()

        let next = PreferencesStore(persistence: saved)
        XCTAssertTrue(next.firstRunPending)
        XCTAssertTrue(FirstRun.shouldOffer(launchedWithoutSessions: false, pending: next.firstRunPending, answered: next.firstRunAnswered),
                      "the first tab was saved, so this launch looks like an upgrade")
    }

    /// Only while a report is on its way would quitting lose something: whether it arrived.
    func testTheReportSheetHoldsTheAppOnlyWhileItSends() async {
        let model = BugReportSheetModel(draft: BugReportDraft(kind: .bug, area: .tabs, title: "A tab came back", description: "After a relaunch."),
                                        record: nil, conversation: nil, collector: collector, sender: sender, settle: .zero, reading: .zero)
        let window = hosted(BugReportSheet(model: model))
        func holds(_ expected: Bool, _ what: String) async {
            let came = await reached { window.contentView?.layoutSubtreeIfNeeded(); return window.preventsApplicationTerminationWhenModal == expected }
            XCTAssertTrue(came, what)
        }
        await holds(false, "gathering")
        _ = await reached { model.canSend }
        await holds(false, "ready")
        sender.isGated = true
        model.send()
        XCTAssertEqual(model.phase, .sending)
        await holds(true, "sending")
        model.cancelSending()
        _ = await reached { model.phase != .sending }
        await holds(false, "stopped")
    }
}
