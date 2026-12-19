import FleetKit
import XCTest
@testable import FlightDeck

/// The sheet's promises: nothing goes before Send, what goes is what was listed, and no state
/// leaves the person stuck.
@MainActor
final class BugReportSheetModelTests: XCTestCase {
    private let collector = FakeBugReportCollector()
    private let sender = FakeBugReportSender()
    private var answers: [BugReportSheetModel.Answer] = []
    private var closes = 0

    override func tearDown() async throws { try? FileManager.default.removeItem(at: collector.root) }

    private func model(title: String = "A tab came back", description: String = "I closed it.") -> BugReportSheetModel {
        BugReportSheetModel(
            draft: BugReportDraft(kind: .bug, area: .tabs, title: title, description: description, session: UUID()),
            record: UUID(), conversation: "api", collector: collector, sender: sender, settle: .milliseconds(20), reading: .milliseconds(20),
            onAnswer: { self.answers.append($0) }, onClose: { self.closes += 1 })
    }

    private struct NeverReady: Error { var phase: BugReportSheetModel.Phase }

    private func ready(_ model: BugReportSheetModel) async throws {
        guard await reached(5, { model.phase == .ready && model.isRead }) else { throw NeverReady(phase: model.phase) }
    }

    func testOpeningCollectsAndSendsNothing() async throws {
        collector.isGated = true
        let model = model()
        XCTAssertEqual(model.phase, .collecting)
        XCTAssertFalse(model.canSend)
        model.send()
        collector.release()
        try await ready(model)
        XCTAssertEqual(model.files.map(\.name), ["about.json"])
        XCTAssertTrue(model.canSend)
        XCTAssertEqual(sender.sent, [], "only Send sends")
        XCTAssertFalse(collector.asked[0].includesTranscript)
    }

    func testSendSendsExactlyTheBundleOnShowAndReportsTheReference() async throws {
        let model = model(title: "  A tab came back \n")
        try await ready(model)
        model.draft.contact = " me@example.com "
        try await ready(model)
        let shown = try XCTUnwrap(collector.made.last)
        model.send()
        XCTAssertEqual(model.phase, .sending)
        model.send()
        let sent = await reached { if case .sent = model.phase { true } else { false } }
        XCTAssertTrue(sent)
        XCTAssertEqual(sender.sent.count, 1, "a second click sends nothing")
        XCTAssertEqual(sender.sent[0].bundle, shown)
        XCTAssertEqual(sender.sent[0].draft, collector.asked.last, "the draft the bundle was made from")
        XCTAssertEqual(sender.sent[0].draft.title, "A tab came back")
        XCTAssertEqual(sender.sent[0].draft.contact, "me@example.com")
        XCTAssertEqual(answers, [.sent(reference: "FD-K7M2XQ4R")])
        XCTAssertEqual(closes, 0, "the reference stays up to be copied")
        XCTAssertTrue(collector.discarded.contains(shown), "nothing is left on disk")
    }

    /// The text may be written into the bundle, so a bundle from before an edit is never sent.
    func testAnEditCollectsAgainAndNothingCanBeSentUntilItHas() async throws {
        let model = model()
        try await ready(model)
        let first = try XCTUnwrap(collector.made.first)
        model.draft.description = "I closed it. No secret."
        XCTAssertEqual(model.phase, .collecting)
        XCTAssertFalse(model.canSend)
        XCTAssertNil(model.directory, "the folder on disk is about to go")
        model.send()
        XCTAssertEqual(sender.sent, [])
        try await ready(model)
        XCTAssertEqual(collector.discarded, [first])
        model.send()
        _ = await reached { !self.sender.sent.isEmpty }
        XCTAssertEqual(sender.sent.map(\.bundle), [collector.made[1]])
        XCTAssertEqual(sender.sent.first?.draft.description, "I closed it. No secret.")
    }

    func testTypingCollectsOnceAfterThePause() async throws {
        let model = model()
        try await ready(model)
        for text in ["a", "ab", "abc"] { model.draft.title = text }
        try await ready(model)
        XCTAssertEqual(collector.asked.map(\.title), ["A tab came back", "abc"])
    }

    func testTheToggleCollectsAgainAndTheListShowsTheConversation() async throws {
        let model = model()
        try await ready(model)
        model.draft.includesTranscript = true
        XCTAssertFalse(model.canSend)
        try await ready(model)
        XCTAssertEqual(collector.asked.map(\.includesTranscript), [false, true])
        XCTAssertEqual(model.files.map(\.name), ["about.json", "conversation.jsonl"])
        model.draft.includesTranscript = false
        try await ready(model)
        XCTAssertEqual(model.files.map(\.name), ["about.json"])
    }

    /// A collector may use one folder per report, so a second run must not start inside the first.
    func testAChangeDuringACollectionWaitsForItAndDropsItsBundle() async throws {
        collector.isGated = true
        let model = model()
        _ = await reached { self.collector.running == 1 }
        model.draft.includesTranscript = true
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(collector.asked.count, 1)
        collector.release()
        try await ready(model)
        XCTAssertEqual(collector.mostAtOnce, 1)
        XCTAssertEqual(collector.discarded, [collector.made[0]])
        XCTAssertEqual(model.files.count, 2, "the stale bundle never reached the sheet")
    }

    func testAFailedSendKeepsTheReportAndTriesTheSameOneAgain() async throws {
        sender.errors = [.refused("Too many reports. Try again in an hour.")]
        let model = model()
        try await ready(model)
        model.send()
        let failed = await reached { model.phase == .failed("Too many reports. Try again in an hour.") && model.canTryAgain }
        XCTAssertTrue(failed, "the server's own sentence")
        XCTAssertEqual(answers, [])
        let copy = collector.root.appendingPathComponent("copy.zip")
        try Data("old".utf8).write(to: copy)
        try model.saveCopy(to: copy)
        XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: collector.made[0].zip))
        model.tryAgain()
        _ = await reached { self.sender.sent.count == 2 }
        XCTAssertEqual(sender.sent[0], sender.sent[1], "the server takes the same id and files as one report")
        XCTAssertEqual(collector.asked.count, 1)
        let sent = await reached { self.answers == [.sent(reference: "FD-K7M2XQ4R")] }
        XCTAssertTrue(sent)
    }

    /// The lost answer may have been a 201: the same id with other files would then be refused (409).
    func testAnEditAfterAFailedSendIsANewReportToTheServer() async throws {
        sender.errors = [.offline]
        let model = model()
        try await ready(model)
        model.send()
        _ = await reached { model.canTryAgain }
        model.draft.title = "Another title"
        try await ready(model)
        model.send()
        _ = await reached { self.sender.sent.count == 2 }
        XCTAssertNotEqual(sender.sent[0].draft.id, sender.sent[1].draft.id)
    }

    func testAFailedCollectionOffersAnotherAndNoCopy() async throws {
        collector.error = .tooLarge(bytes: 31_000_000)
        let model = model()
        _ = await reached { model.canTryAgain }
        XCTAssertEqual(model.phase, .failed("The files come to 31 MB, which is more than a report can hold."))
        XCTAssertNil(model.archive)
        XCTAssertFalse(model.canSend)
        collector.error = nil
        model.tryAgain()
        try await ready(model)
        XCTAssertEqual(sender.sent, [], "trying again after a failed collection only collects")
    }

    /// It is shown, so that the file can be found and taken out, and no press sends it as it is.
    func testAReportThatCannotFitSaysWhichFileToRemoveAndIsNeverSent() async throws {
        collector.oversized = "intake-plan.md"
        let model = model()
        let canTry = await reached { model.canTryAgain }
        XCTAssertTrue(canTry)
        XCTAssertEqual(model.phase, .failed("This report is too big to send, even with its logs cut short. Press Show files, move intake-plan.md to the Trash, then press Try again."))
        XCTAssertNotNil(model.directory)
        XCTAssertFalse(model.files.isEmpty)
        XCTAssertFalse(model.canSend)
        model.send()
        model.tryAgain()
        let stillTooBig = await reached { self.collector.made.count == 2 && model.canTryAgain }
        XCTAssertTrue(stillTooBig)
        XCTAssertEqual(sender.sent, [])

        collector.oversized = nil
        collector.isChangedByHand = true
        model.tryAgain()
        try await ready(model)
        XCTAssertEqual(sender.sent, [], "the new list is looked at first")
        model.send()
        let isSent = await reached { self.sender.sent.count == 1 }
        XCTAssertTrue(isSent)
    }

    /// Edited after that, it is another report, so the sheet goes on saying that one may be there already.
    func testAnUnconfirmedReportIsKeptForTheNextPressAndRemembered() async throws {
        sender.errors = [.uncertain]
        let model = model()
        try await ready(model)
        model.send()
        let canTry = await reached { model.canTryAgain }
        XCTAssertTrue(canTry)
        model.tryAgain()
        let isSent = await reached { if case .sent = model.phase { true } else { false } }
        XCTAssertTrue(isSent)
        XCTAssertEqual(collector.made.count, 1, "the same bundle")
        XCTAssertEqual(sender.sent.map(\.draft.id), [sender.sent[0].draft.id, sender.sent[0].draft.id])

        sender.errors = [.uncertain]
        let edited = self.model()
        try await ready(edited)
        edited.send()
        _ = await reached { edited.canTryAgain }
        edited.draft.description += " Twice."
        try await ready(edited)
        XCTAssertTrue(edited.arrival?.hasPrefix("The report may already have arrived.") == true, edited.arrival ?? "none")
    }

    func testEachErrorIsAPlainSentence() {
        func sentence(_ error: BugReportError, transcript: Bool = false) -> String {
            BugReportSheetModel.sentence(error, includesTranscript: transcript)
        }
        XCTAssertEqual(sentence(.offline), "Flight Deck could not reach the report server. Check your internet connection.")
        XCTAssertEqual(sentence(.uncertain), "The report server did not confirm the report. It may have arrived all the same, and trying again cannot send it twice.")
        XCTAssertEqual(sentence(.nothingToCollect), "Flight Deck found nothing to put in the report.")
        XCTAssertTrue(sentence(.tooLarge(bytes: 1), transcript: true).hasSuffix("Try it without the conversation."))
    }

    func testDontSendAnswersNoClosesAndLeavesNothingOnDisk() async throws {
        let model = model()
        try await ready(model)
        model.dontSend()
        XCTAssertEqual(answers, [.declined])
        XCTAssertEqual(closes, 1)
        model.putAway()
        XCTAssertEqual(collector.discarded, collector.made)
        XCTAssertEqual(sender.sent, [])
    }

    func testClosingDuringACollectionDropsItsBundle() async throws {
        collector.isGated = true
        let model = model()
        _ = await reached { self.collector.running == 1 }
        model.putAway()
        collector.release()
        let dropped = await reached { self.collector.discarded.count == 1 }
        XCTAssertTrue(dropped)
        XCTAssertEqual(answers, [], "closing is not an answer")
    }

    func testNothingChangesWhileItIsBeingSent() async throws {
        sender.isGated = true
        let model = model()
        try await ready(model)
        model.send()
        XCTAssertTrue(model.isLocked)
        model.dontSend()
        model.draft.title = "late"
        XCTAssertEqual(model.phase, .sending)
        XCTAssertEqual(answers, [])
        sender.release()
        let sent = await reached { self.answers == [.sent(reference: "FD-K7M2XQ4R")] }
        XCTAssertTrue(sent)
    }

    func testAnEmptyOrOverlongTextCannotBeSent() async throws {
        let model = model(title: "", description: "")
        try await ready(model)
        XCTAssertFalse(model.canSend)
        XCTAssertEqual(model.problem, "Fill in the first two boxes to send this.")
        model.draft.title = String(repeating: "a", count: 201)
        model.draft.description = "d"
        try await ready(model)
        XCTAssertFalse(model.canSend)
        XCTAssertEqual(model.problem, "The title is 201 characters long. The limit is 200.")
        model.send()
        XCTAssertEqual(sender.sent, [])
    }

    // MARK: What is sent is what is shown

    private func failed(_ model: BugReportSheetModel) async -> Bool {
        await reached { model.canTryAgain }
    }

    /// `.disabled` does not take the keys from a focused text box, so text got in during "Sending…",
    /// and Try again sent the files made before it.
    func testTextChangedDuringASendThatFailsIsNeverSentUnseen() async throws {
        sender.errors = [.offline]
        sender.isGated = true
        let model = model()
        try await ready(model)
        model.send()
        model.draft.description = "Without the secret."
        sender.release()
        let hasFailed = await failed(model)
        XCTAssertTrue(hasFailed)
        model.tryAgain()
        try await ready(model)
        XCTAssertEqual(sender.sent.count, 1, "Try again showed the new files and sent nothing")
        XCTAssertNotNil(model.note)
        model.send()
        _ = await reached { self.sender.sent.count == 2 }
        XCTAssertEqual(sender.sent[1].draft.description, "Without the secret.")
        XCTAssertEqual(sender.sent[1].bundle, collector.made.last)
    }

    func testAFileRemovedInTheFinderMakesANewListAndWaitsForAnotherPress() async throws {
        sender.errors = [.offline]
        let model = model()
        try await ready(model)
        collector.isChangedByHand = true
        model.send()
        try await ready(model)
        XCTAssertEqual(sender.sent, [])
        XCTAssertEqual(collector.made.count, 2)
        XCTAssertEqual(model.note, "You changed the files, so this list is new. Look at it, then press Send.")
        model.send()
        let hasFailed = await failed(model)
        XCTAssertTrue(hasFailed)
        collector.isChangedByHand = true
        model.tryAgain()
        try await ready(model)
        XCTAssertEqual(sender.sent.count, 1, "nor does Try again send what they removed")
    }

    func testEveryBundleHasItsOwnIdAndOnlyARetryKeepsIt() async throws {
        let model = model()
        try await ready(model)
        model.draft.title = "Another title"
        try await ready(model)
        XCTAssertNotEqual(collector.asked[0].id, collector.asked[1].id)
        sender.errors = [.offline]
        model.send()
        _ = await failed(model)
        model.tryAgain()
        _ = await reached { self.answers.count == 1 }
        XCTAssertEqual(sender.sent.map(\.draft.id), [collector.asked[1].id, collector.asked[1].id])
    }

    func testAnIdTheServerWillNotTakeMeansANewReportToLookAt() async throws {
        sender.errors = [.idUnusable]
        let model = model()
        try await ready(model)
        model.send()
        _ = await failed(model)
        XCTAssertNil(model.archive)
        model.tryAgain()
        try await ready(model)
        XCTAssertEqual(sender.sent.count, 1)
        XCTAssertNotEqual(collector.asked[0].id, collector.asked[1].id)
    }

    /// The boxes keep what the person wrote; what goes instead is shown, and marked.
    func testWhatIsReplacedIsShownBeforeItIsSent() async throws {
        collector.mask = { $0.replacingOccurrences(of: "Acme", with: "account-1") }
        let model = model(title: "Acme came back", description: "I closed\n\nAcme twice.")
        try await ready(model)
        XCTAssertTrue(model.isMasked)
        XCTAssertEqual(model.outgoing.title, [.init(text: "account-1", isReplaced: true), .init(text: " came back", isReplaced: false)])
        XCTAssertEqual(model.outgoing.description.map(\.text).joined(), "I closed\n\naccount-1 twice.")
        XCTAssertEqual(model.outgoing.description.filter(\.isReplaced).map(\.text), ["account-1"])
        XCTAssertEqual(model.draft.title, "Acme came back")
        model.draft.title = "It came back"; model.draft.description = "Twice."
        try await ready(model)
        XCTAssertFalse(model.isMasked)
    }

    func testAReplacementThatIsTooLongIsSaidBeforeTheSend() async throws {
        collector.mask = { $0.replacingOccurrences(of: "x", with: "<email>") }
        let model = model(title: String(repeating: "x", count: 190))
        try await ready(model)
        XCTAssertFalse(model.canSend)
        XCTAssertEqual(model.problem, "The title is 1330 characters long. The limit is 200.")
    }

    // MARK: Stopping

    func testCancelStopsTheSendAndNothingResumesIt() async throws {
        sender.isGated = true
        let model = model()
        try await ready(model)
        model.send()
        _ = await reached { self.sender.sent.count == 1 }
        model.cancelSending()
        try await ready(model)
        XCTAssertTrue(model.arrival?.hasPrefix("Sending was stopped. The report may already have arrived.") == true)
        XCTAssertEqual(answers, [])
        sender.release()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(sender.sent.count, 1)
        XCTAssertEqual(model.phase, .ready)
        model.send()
        let sent = await reached { self.answers.count == 1 }
        XCTAssertTrue(sent)
        XCTAssertEqual(sender.sent[0], sender.sent[1], "one report to the server, should the first have arrived")
        XCTAssertNil(model.arrival)
    }

    func testClosingTheSheetStopsTheSend() async throws {
        sender.isGated = true
        let model = model()
        try await ready(model)
        model.send()
        _ = await reached { self.sender.sent.count == 1 }
        model.putAway()
        let gone = await reached { self.collector.finishes > 0 && self.collector.discarded == self.collector.made }
        XCTAssertTrue(gone)
        XCTAssertEqual(answers, [])
        XCTAssertEqual(sender.sent.count, 1)
    }

    /// Escape is the same button as "Don't send".
    func testWhatThePersonWroteIsNotThrownAwayWithoutAsking() async throws {
        let model = model()
        try await ready(model)
        model.draft.description += " And again today."
        model.dontSend()
        XCTAssertTrue(model.asksToDiscard)
        XCTAssertEqual(answers, [])
        XCTAssertEqual(closes, 0)
        model.discardAndClose()
        XCTAssertEqual(answers, [.declined])
        XCTAssertEqual(closes, 1)
    }

    // MARK: Files

    func testACopyOutlivesTheFilesAndOneThatIsGoneIsAnError() async throws {
        let model = model()
        try await ready(model)
        let held = try model.copy(), zip = collector.made[0].zip
        XCTAssertEqual(held, Data("zip 0".utf8))
        let place = collector.root.appendingPathComponent("copy.zip")
        try Data("old".utf8).write(to: place)
        try FileManager.default.removeItem(at: zip)
        XCTAssertThrowsError(try model.saveCopy(to: place))
        XCTAssertEqual(try Data(contentsOf: place), Data("old".utf8), "a failed copy leaves what was there")
    }

    func testTheSheetSaysWhereNamesMayStay() async throws {
        let model = model()
        try await ready(model)
        XCTAssertEqual(model.namesStay, "Names or private details inside your title and description may remain, because Flight Deck removes only those it recognizes.")
        model.draft.includesTranscript = true
        try await ready(model)
        XCTAssertEqual(model.namesStay, "Names or private details inside your title and description and the conversation may remain, because Flight Deck removes only those it recognizes.")
        model.draft.includesTranscript = false
        try await ready(model)
        XCTAssertEqual(model.namesStay, "Names or private details inside your title and description may remain, because Flight Deck removes only those it recognizes.")
    }

    func testTheTextCanBeWrittenWhileTheFilesAreGathered() async throws {
        collector.isGated = true
        let model = model()
        _ = await reached { self.collector.running == 1 }
        XCTAssertFalse(model.isLocked)
        XCTAssertTrue(model.progress.hasPrefix("Gathering the files."))
        model.draft.title = "Written meanwhile"
        collector.release()
        try await ready(model)
        XCTAssertEqual(collector.asked.last?.title, "Written meanwhile")
        model.draft.title = "And after"
        XCTAssertEqual(model.progress, "Updating the files…")
    }
}
