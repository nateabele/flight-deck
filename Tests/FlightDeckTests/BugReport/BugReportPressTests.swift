import SwiftUI
import XCTest
@testable import FlightDeck

/// A press is for what the person has read, so one that lands just after the sheet changed is for
/// what stood there before: a second Space, or the second half of a double click. Every case here
/// runs at the sheet's real second.
@MainActor
final class BugReportPressTests: XCTestCase {
    private let collector = FakeBugReportCollector()
    private let sender = FakeBugReportSender()
    private var answers: [BugReportSheetModel.Answer] = []
    private var closes = 0
    /// Milliseconds between the two presses.
    private let gaps = [60, 120, 300, 700]

    override func tearDown() async throws { try? FileManager.default.removeItem(at: collector.root) }

    private func model() -> BugReportSheetModel {
        BugReportSheetModel(draft: BugReportDraft(kind: .bug, area: .tabs, title: "A tab came back", description: "I closed it.", session: UUID()),
                            record: UUID(), conversation: "api", collector: collector, sender: sender, settle: .milliseconds(20),
                            onAnswer: { self.answers.append($0) }, onClose: { self.closes += 1 })
    }

    private func wait(_ milliseconds: Int) async throws { try await Task.sleep(for: .milliseconds(milliseconds)) }
    private func isReady(_ model: BugReportSheetModel) async -> Bool { await reached { model.phase == .ready } }
    private func hasFailed(_ model: BugReportSheetModel) async -> Bool { await reached { if case .failed = model.phase { true } else { false } } }

    /// What is up now has been there long enough to be read.
    private func read(_ model: BugReportSheetModel) async throws {
        let ready = await isReady(model)
        XCTAssertTrue(ready)
        try await wait(1200)
    }

    /// Nothing went at the second press, and the third, once it is read, sends what is shown.
    private func assertOnlyAReadReportGoes(_ model: BugReportSheetModel, sent before: Int, _ gap: Int, line: UInt = #line) async throws {
        try await wait(100)
        XCTAssertEqual(sender.sent.count, before, "\(gap) ms", line: line)
        try await wait(1200)
        model.send()
        let sent = await reached { self.sender.sent.count == before + 1 }
        XCTAssertTrue(sent, "\(gap) ms: a later press still works", line: line)
        XCTAssertEqual(sender.sent.last?.bundle, collector.made.last, line: line)
        model.putAway()
    }

    func testASecondPressDoesNotSendTheListThatReplacedChangedFiles() async throws {
        for gap in gaps {
            let model = model()
            try await read(model)
            let before = sender.sent.count
            collector.isChangedByHand = true
            model.send()
            try await wait(gap)
            model.send()
            try await assertOnlyAReadReportGoes(model, sent: before, gap)
        }
    }

    /// Send stands where Try again stood.
    func testASecondPressAfterTryAgainDoesNotSendItsNewBundle() async throws {
        for gap in gaps {
            sender.errors = [.idUnusable]
            let model = model()
            try await read(model)
            model.send()
            let failed = await hasFailed(model)
            XCTAssertTrue(failed)
            try await wait(1200)
            let before = sender.sent.count
            model.tryAgain()
            try await wait(gap)
            model.send()
            try await assertOnlyAReadReportGoes(model, sent: before, gap)
        }
    }

    /// And Try again where Send stood, when the sending fails at once.
    func testASecondPressOfSendIsNotATryAgain() async throws {
        for gap in gaps {
            sender.errors = [.offline, .offline]
            let model = model()
            try await read(model)
            let before = sender.sent.count
            model.send()
            try await wait(gap)
            model.tryAgain()
            try await wait(100)
            XCTAssertEqual(sender.sent.count, before + 1, "\(gap) ms")
            model.putAway()
            sender.errors = []
        }
    }

    func testAPressAsTheFirstGatheringFinishesSendsNothing() async throws {
        for gap in gaps {
            collector.isGated = true
            let model = model()
            _ = await reached { self.collector.running == 1 }
            model.send()
            let before = sender.sent.count
            collector.release()
            let ready = await isReady(model)
            XCTAssertTrue(ready)
            try await wait(gap)
            model.send()
            try await assertOnlyAReadReportGoes(model, sent: before, gap)
        }
    }

    func testAPressJustAfterTheTextChangedSendsNothing() async throws {
        for gap in gaps {
            let model = model()
            try await read(model)
            let before = sender.sent.count
            model.draft.description += " Twice."
            model.send()
            let ready = await isReady(model)
            XCTAssertTrue(ready)
            try await wait(gap)
            model.send()
            try await assertOnlyAReadReportGoes(model, sent: before, gap)
        }
    }

    /// The report waited behind another sheet, gathered and long since "read". It comes up in that one's
    /// place, so the second half of a double click there would land on its Send.
    func testAReportThatWaitedBehindAnotherSheetIsReadOnlyOnceItIsUp() async throws {
        let model = model()
        try await read(model)
        XCTAssertTrue(model.canSend)
        let host = NSHostingView(rootView: BugReportSheet(model: model))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        // Never ordered in: no window appears.
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let isNew = await reached(1) { !model.canSend }
        XCTAssertTrue(isNew, "Send was on the moment the sheet came up")
        model.send()
        XCTAssertEqual(sender.sent.count, 0)
        try await wait(1200)
        XCTAssertTrue(model.canSend)
        window.contentView = nil
        model.putAway()
    }

    // MARK: Escape

    /// Escape is Cancel while it is being sent and "Don't send" after. Twice quickly must not say no to
    /// a report that may have arrived.
    func testASecondEscapeAfterCancelIsNoNo() async throws {
        for gap in gaps {
            sender.isGated = true
            let model = model()
            try await read(model)
            let before = sender.sent.count
            model.send()
            _ = await reached { self.sender.sent.count == before + 1 }
            model.cancelSending()
            let ready = await isReady(model)
            XCTAssertTrue(ready)
            try await wait(gap)
            model.dontSend()
            XCTAssertEqual(answers, [], "\(gap) ms")
            XCTAssertEqual(closes, 0, "\(gap) ms")
            sender.release()
            try await wait(1200)
            model.dontSend()
            XCTAssertEqual(answers, [.declined], "once it is meant, it counts")
            XCTAssertNotNil(model.arrival, "it may have arrived, whatever came after")
            answers = []; closes = 0
            model.putAway()
        }
    }

    // MARK: All of it can be seen

    /// A title of 200 wide letters ran out of sight after four lines, with Send on.
    func testEveryLineOfALongTitleIsInTheSheet() async throws {
        func height(_ title: String) async -> CGFloat {
            let model = BugReportSheetModel(draft: BugReportDraft(kind: .bug, area: .tabs, title: title, description: "d"), record: UUID(), conversation: nil,
                                            collector: collector, sender: sender)
            _ = await isReady(model)
            return NSHostingView(rootView: BugReportSheet(model: model)).fittingSize.height
        }
        let four = await height(String(repeating: "W", count: 120)), all = await height(String(repeating: "W", count: 200))
        XCTAssertGreaterThan(all, four + 20)
    }

    /// The placeholder of a picture that is not there draws nothing.
    func testAnObjectPlaceholderIsTakenOutOfAnAgentsText() {
        XCTAssertEqual(BugReportWords.visible("a\u{FFFC}b\u{1D159}c"), "abc")
    }
}
