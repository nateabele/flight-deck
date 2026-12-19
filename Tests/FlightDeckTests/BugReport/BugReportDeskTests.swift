import FleetKit
import XCTest
@testable import FlightDeck

/// How often an agent may ask, what it is told, and what survives a relaunch.
@MainActor
final class BugReportDeskTests: XCTestCase {
    private let collector = FakeBugReportCollector()
    private let sender = FakeBugReportSender()
    private var defaults: UserDefaults!
    private let suite = "BugReportDeskTests-\(UUID().uuidString)"
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("bug-reports-\(UUID().uuidString)/bug-reports.json")
    private let tab = UUID(), other = UUID()

    override func setUp() async throws { defaults = UserDefaults(suiteName: suite) }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        try? FileManager.default.removeItem(at: collector.root)
    }

    /// Moved by the tests about days and seconds.
    private var now = Date()

    private func desk() -> BugReportDesk {
        let desk = BugReportDesk(defaults: defaults, now: { self.now })
        desk.connect(ledger: BugReportLedger(url: file), collector: self.collector, sender: sender,
                     names: .init(tab: { $0 == self.tab ? "api" : nil }, intake: { _ in "Billing" }))
        return desk
    }

    private func asked(_ area: String = "tabs", title: String = "t", kind: String = "bug", description: String = "d",
                       intake: String? = nil) -> WireBugReportDraft {
        WireBugReportDraft(kind: kind, area: area, title: title, description: description, intake: intake)
    }

    /// Opens the notice's draft and sends it.
    private func send(_ desk: BugReportDesk) async throws {
        desk.review(try XCTUnwrap(desk.waiting), conversation: nil)
        let sheet = try XCTUnwrap(desk.sheet)
        let isReady = await reached { sheet.canSend }
        XCTAssertTrue(isReady)
        sheet.send()
        let sent = await reached { if case .sent = sheet.phase { true } else { false } }
        XCTAssertTrue(sent)
        sheet.done()
    }

    private func refusal(_ result: Result<WireBugReport, BugReportDesk.Refusal>) -> String? {
        if case .failure(let refusal) = result { refusal.code } else { nil }
    }

    /// FleetKit cannot see the app's enums, so the wire's lists are a second copy. This holds them equal.
    func testTheWiresListsAreTheContracts() {
        XCTAssertEqual(BugReportLimits.areas, BugReportDraft.Area.allCases.map(\.rawValue))
        XCTAssertEqual(BugReportLimits.kinds, [BugReportDraft.Kind.bug, .struggle].map(\.rawValue))
    }

    func testOpeningOffersADraftAndOpensNoSheet() throws {
        let desk = desk()
        let report = try desk.open(asked(), opener: tab).get()
        XCTAssertEqual(report.state, "drafted")
        XCTAssertNil(report.reference)
        XCTAssertNil(desk.sheet, "a sheet would take the keys from whatever the person is typing in")
        XCTAssertEqual(desk.waiting?.id, report.id)
        XCTAssertEqual(desk.waiting?.session, tab, "about the tab that asked, unless it says otherwise")
        XCTAssertEqual(collector.asked, [], "nothing is gathered until the person looks")
    }

    func testRepeatedDraftsForOneAreaAreOneReportWithTheNewestText() throws {
        let desk = desk()
        let first = try desk.open(asked(title: "first"), opener: tab).get()
        XCTAssertEqual(try desk.open(asked(title: "second"), opener: tab).get().id, first.id)
        XCTAssertEqual(desk.waiting?.text?.title, "second")
        XCTAssertNotEqual(try desk.open(asked("planning"), opener: tab).get().id, first.id)
        XCTAssertEqual(desk.waitingCount, 2)
    }

    /// Two tabs that hit one fault are one question, and its answer is for both.
    func testDraftsForOneAreaFromTwoTabsAreOneQuestion() throws {
        let desk = desk()
        let first = try desk.open(asked(title: "first"), opener: tab).get()
        XCTAssertEqual(try desk.open(asked(title: "second"), opener: other).get().id, first.id)
        XCTAssertEqual(desk.waitingCount, 1)
        XCTAssertEqual(desk.waiting?.text?.title, "first", "the notice names the tab that wrote it")
        XCTAssertEqual(try desk.status(first.id, opener: other).get().state, "drafted")
        desk.decline(first.id)
        XCTAssertEqual(try self.desk().status(first.id, opener: other).get().state, "declined")
        XCTAssertEqual(refusal(desk.open(asked(), opener: other)), "declined")
    }

    func testANoAnswersEverythingThatTabHasWaitingAndNobodyElses() throws {
        let desk = desk()
        let ids = try ["tabs", "planning"].map { try desk.open(asked($0), opener: tab).get().id }
        let theirs = try desk.open(asked("phone"), opener: other).get().id
        desk.decline(ids[0])
        XCTAssertEqual(try ids.map { try desk.status($0, opener: tab).get().state }, ["declined", "declined"])
        XCTAssertEqual(desk.waiting?.id, theirs)
    }

    /// One "no" for every tab that asked it.
    func testANoToASharedDraftAnswersWhatTheOtherTabHasWaitingToo() throws {
        let desk = desk()
        let shared = try desk.open(asked("tabs"), opener: tab).get().id
        let theirs = try desk.open(asked("phone"), opener: other).get().id
        XCTAssertEqual(try desk.open(asked("tabs"), opener: other).get().id, shared)
        let third = UUID(), unasked = try desk.open(asked("hosts"), opener: third).get().id
        desk.decline(shared)
        XCTAssertEqual(try desk.status(theirs, opener: other).get().state, "declined")
        XCTAssertEqual(desk.waiting?.id, unasked, "a tab that asked something else was not told no")
    }

    func testNoMoreThanThreeWait() throws {
        let desk = desk()
        for area in ["tabs", "planning", "phone"] { _ = try desk.open(asked(area), opener: UUID()).get() }
        XCTAssertEqual(refusal(desk.open(asked("hosts"), opener: UUID())), "too_many_waiting")
        XCTAssertEqual(refusal(desk.open(asked("hosts"), opener: nil)), "too_many_waiting")
        XCTAssertNil(refusal(desk.open(asked("phone"), opener: UUID())), "this one asks nothing more")
        XCTAssertEqual(desk.waitingCount, 3)
    }

    /// OpenCode's tabs share a server that has no tab's token, so its "no" cannot be one tab's.
    func testACallerWithNoTabHearsANoForADay() throws {
        let desk = desk()
        desk.decline(try desk.open(asked(), opener: nil).get().id)
        XCTAssertEqual(refusal(desk.open(asked("phone"), opener: nil)), "declined")
        XCTAssertNil(refusal(desk.open(asked("phone"), opener: other)), "a tab was not told no")
        now += BugReportDesk.day - 60
        XCTAssertEqual(refusal(desk.open(asked("hosts"), opener: nil)), "declined")
        now += 120
        XCTAssertNil(refusal(desk.open(asked("hosts"), opener: nil)))
    }

    /// The next draft's buttons appear where the last one's were, under a pointer about to click.
    func testAClickMeantForTheLastDraftDoesNothingToTheNext() throws {
        let desk = desk()
        let first = try desk.open(asked(), opener: tab).get().id
        _ = try desk.open(asked("phone"), opener: other).get()
        func click(_ id: UUID? = nil) {
            guard let record = desk.records.first(where: { $0.id == (id ?? desk.waiting?.id) }) else { return }
            desk.fromNotice(record) { desk.decline(record.id) }
        }
        click()
        XCTAssertEqual(desk.waitingCount, 2, "it has only just appeared")
        now += 1
        click()
        XCTAssertEqual(desk.waitingCount, 1)
        click()
        click(first)
        XCTAssertEqual(desk.waitingCount, 1)
        now += 1
        click()
        XCTAssertEqual(desk.waitingCount, 0)
    }

    // MARK: What the person is told

    /// The socket takes anything, whatever the CLI checks.
    func testTextNobodyCouldSeeIsTakenOut() throws {
        let desk = desk()
        let hidden = "Line one\u{200B}\u{202E}\u{E0041}\u{FE0F}\u{3164}\u{0}\u{1B}[8m" + String(repeating: "\n \u{2028}\t", count: 80) + "my key is below"
        _ = try desk.open(asked(title: "A tab\n\n\ncame\u{2029}back\u{202E}", description: hidden), opener: tab).get()
        XCTAssertEqual(desk.waiting?.text?.title, "A tab came back")
        XCTAssertEqual(desk.waiting?.text?.description, "Line one[8m\n\n    my key is below")
        XCTAssertEqual(BugReportWords.visible("wide" + String(repeating: "\u{3000}", count: 400) + "gap"), "wide gap")
        XCTAssertEqual(BugReportWords.visible("  let a = 1\n    return 界 — é 🎉"), "let a = 1\n    return 界 — é 🎉", "what can be seen stays")
        XCTAssertEqual(refusal(desk.open(asked("phone", title: "\u{200B}\u{2060}"), opener: tab)), "bad_report")
    }

    func testAnIntakeIsAnIdAndNothingElse() throws {
        let desk = desk()
        XCTAssertEqual(refusal(desk.open(asked(intake: "../../x my secret"), opener: tab)), "bad_report")
        let id = UUID()
        _ = try desk.open(asked(intake: id.uuidString.lowercased()), opener: tab).get()
        XCTAssertEqual(desk.waiting?.intake, id.uuidString)
    }

    func testTheSheetSaysWhoWroteItAndWhatItIsAbout() throws {
        let desk = desk()
        _ = try desk.open(asked("planning", kind: "struggle", intake: UUID().uuidString), opener: tab).get()
        desk.review(try XCTUnwrap(desk.waiting))
        let sheet = try XCTUnwrap(desk.sheet)
        XCTAssertEqual(sheet.writer, "the agent in “api”")
        XCTAssertEqual(sheet.about, "About: tab “api”, planning request “Billing”")
        XCTAssertEqual(sheet.conversation, "api")
        XCTAssertEqual(BugReportWords.filed(.struggle, .planning), "Filed as: trouble using planning")
        XCTAssertEqual(BugReportWords.filed(.bug, .phone), "Filed as: something went wrong with the phone app")
        XCTAssertEqual(BugReportWords.writer(opener: other, tab: nil), "an agent in a tab that is closed now")
        XCTAssertEqual(BugReportWords.writer(opener: nil, tab: nil), "a command that ran outside any tab")
        XCTAssertEqual(BugReportWords.name("a\n\u{202E}b" + String(repeating: "c", count: 90)).count, 62, "a tab's name is its agent's to choose")
        desk.sheet = nil
        desk.reportFromHelp(about: tab, conversation: "api")
        XCTAssertNil(desk.sheet?.writer, "the person writes that one")
    }

    func testHelpOffersTheDraftThatWaits() async throws {
        let desk = desk()
        let id = try desk.open(asked(title: "kept"), opener: tab).get().id
        desk.reportFromHelp(about: nil, conversation: nil)
        let help = try XCTUnwrap(desk.sheet)
        XCTAssertNil(help.record)
        XCTAssertEqual(help.offer?.title, "kept")
        help.draft.title = "my own"
        XCTAssertNil(help.offer, "opening the other would put this away")
        help.draft.title = ""
        help.offer?.open()
        XCTAssertEqual(desk.sheet?.record, id)
        XCTAssertEqual(try desk.status(id, opener: tab).get().state, "drafted")
        desk.sheet = nil
        defaults.set(false, forKey: BugReportPreference.agentDraftsKey)
        desk.reportFromHelp(about: nil, conversation: nil)
        XCTAssertNil(desk.sheet?.offer, "turned off in Settings")
    }

    // MARK: The file

    /// A newer build's words must not cost this one the record of a "no".
    func testAValueThisBuildDoesNotKnowErasesNothing() throws {
        let saved = desk()
        saved.decline(try saved.open(asked(), opener: tab).get().id)
        _ = try saved.open(asked("phone"), opener: other).get()
        var records = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        records[0]["area"] = "moon"; records[0]["kind"] = "praise"
        records[1]["state"] = "postponed"
        try JSONSerialization.data(withJSONObject: records + [["nothing": "known"]]).write(to: file)
        let desk = desk()
        XCTAssertEqual(refusal(desk.open(asked(), opener: tab)), "declined")
        XCTAssertNil(desk.waiting, "an unknown state asks nothing")
        XCTAssertEqual(desk.records.count, 2)
    }

    func testADraftThePersonHasOpenKeepsItsText() throws {
        let desk = desk()
        _ = try desk.open(asked(title: "first"), opener: tab).get()
        desk.review(try XCTUnwrap(desk.waiting), conversation: "api")
        _ = try desk.open(asked(title: "second"), opener: tab).get()
        XCTAssertEqual(desk.records.first?.text?.title, "first")
        XCTAssertEqual(desk.sheet?.draft.title, "first")
        XCTAssertNil(desk.waiting, "no notice under the sheet it opened")
    }

    func testAfterANoTheTabMayNotAskAgainEvenAfterARelaunch() throws {
        let first = desk()
        let id = try first.open(asked(), opener: tab).get().id
        first.decline(id)
        XCTAssertNil(first.waiting)
        XCTAssertEqual(refusal(first.open(asked(), opener: tab)), "declined")
        XCTAssertEqual(refusal(first.open(asked("planning"), opener: tab)), "declined")
        XCTAssertNil(refusal(first.open(asked(), opener: other)), "another tab has not been told no")
        let relaunched = desk()
        XCTAssertEqual(refusal(relaunched.open(asked("phone"), opener: tab)), "declined")
        XCTAssertEqual(try relaunched.status(id, opener: tab).get().state, "declined")
    }

    func testAWaitingDraftSurvivesARelaunchAndTheFileIsPrivate() throws {
        let id = try desk().open(asked(title: "kept"), opener: tab).get().id
        XCTAssertEqual(desk().waiting?.id, id)
        XCTAssertEqual(desk().waiting?.text?.title, "kept")
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testStoppingAgentsTurnsDraftsOffAndAnswersTheWaitingOnes() throws {
        let desk = desk()
        let id = try desk.open(asked(), opener: tab).get().id
        _ = try desk.open(asked(), opener: other).get()
        desk.stopAgentDrafts()
        XCTAssertFalse(BugReportPreference.allowsAgentDrafts(defaults))
        XCTAssertNil(desk.waiting)
        XCTAssertEqual(try desk.status(id, opener: tab).get().state, "declined")
        XCTAssertEqual(refusal(desk.open(asked(), opener: UUID())), "reports_off")
        XCTAssertEqual(refusal(desk.open(asked(), opener: nil)), "reports_off")
        desk.reportFromHelp(about: nil, conversation: nil)
        XCTAssertNotNil(desk.sheet, "the person may always report")
    }

    func testTheReferenceComesBackThroughStatusToTheTabThatAsked() async throws {
        let desk = desk()
        let id = try desk.open(asked(), opener: tab).get().id
        desk.review(try XCTUnwrap(desk.waiting), conversation: nil)
        let sheet = try XCTUnwrap(desk.sheet)
        let isReady = await reached { sheet.canSend }
        XCTAssertTrue(isReady)
        sheet.send()
        let sent = await reached { desk.records.first?.state == .sent }
        XCTAssertTrue(sent)
        XCTAssertEqual(try desk.status(id, opener: tab).get(), WireBugReport(id: id, state: "sent", reference: "FD-K7M2XQ4R"))
        XCTAssertEqual(try desk.status(id, opener: nil).get().reference, "FD-K7M2XQ4R")
        XCTAssertEqual(refusal(desk.status(id, opener: other)), "unknown_report")
        XCTAssertNil(desk.records.first?.text, "the text is not kept once it is sent")
        sheet.done()
        XCTAssertNil(desk.sheet)
    }

    func testAfterASentReportThatAreaWaitsADay() async throws {
        let desk = desk()
        let id = try desk.open(asked(), opener: tab).get().id
        try await send(desk)
        guard case .failure(let refusal) = desk.open(asked(), opener: tab) else { return XCTFail("asked again") }
        XCTAssertEqual(refusal, .init(code: "already_reported", message: "A report about that area was already sent today (FD-K7M2XQ4R). Do not offer another."))
        XCTAssertNil(self.refusal(desk.open(asked("phone"), opener: tab)), "another area is another fault")
        now += BugReportDesk.day + 1
        XCTAssertNotEqual(try desk.open(asked(), opener: tab).get().id, id)
        XCTAssertEqual(try desk.status(id, opener: tab).get().state, "sent")
    }

    func testTheSheetsDontSendIsTheNo() throws {
        let desk = desk()
        let id = try desk.open(asked(), opener: tab).get().id
        desk.review(try XCTUnwrap(desk.waiting), conversation: nil)
        desk.sheet?.dontSend()
        XCTAssertNil(desk.sheet)
        XCTAssertEqual(try desk.status(id, opener: tab).get().state, "declined")
    }

    func testASheetClosedWithoutAnAnswerLeavesTheDraftWaiting() throws {
        let desk = desk()
        let id = try desk.open(asked(), opener: tab).get().id
        desk.review(try XCTUnwrap(desk.waiting), conversation: nil)
        desk.sheet = nil
        XCTAssertEqual(desk.waiting?.id, id)
    }

    /// Help works with no tab and no agent, and closing it is not a "no" to a tab.
    func testHelpOpensAnEmptyDraftDirectlyAndLeavesNoRecord() throws {
        let desk = desk()
        desk.reportFromHelp(about: nil, conversation: nil)
        let sheet = try XCTUnwrap(desk.sheet)
        XCTAssertEqual(sheet.draft.title, "")
        XCTAssertNil(sheet.draft.session)
        XCTAssertNil(sheet.conversation)
        desk.reportFromHelp(about: tab, conversation: "api")
        XCTAssertTrue(desk.sheet === sheet, "a second click keeps what was typed")
        sheet.dontSend()
        XCTAssertNil(desk.sheet)
        XCTAssertEqual(desk.records, [])
        XCTAssertNil(refusal(desk.open(asked(), opener: tab)))
    }

    func testABadDraftIsRefusedInWords() {
        let desk = desk()
        XCTAssertEqual(refusal(desk.open(asked("moon"), opener: tab)), "bad_report")
        XCTAssertEqual(refusal(desk.open(asked(kind: "praise"), opener: tab)), "bad_report")
        XCTAssertEqual(refusal(desk.open(asked(title: String(repeating: "a", count: 201)), opener: tab)), "bad_report")
        XCTAssertEqual(desk.records, [])
    }

    func testAnOldAnswerIsForgottenWhenTheServerForgetsTheReport() {
        let now = Date()
        let ledger = BugReportLedger(url: file)
        let records = [89.0, 91.0].map { days in
            BugReportRecord(id: UUID(), opener: tab, kind: .bug, area: .tabs, state: .sent, updated: now.addingTimeInterval(-days * 86_400))
        }
        ledger.save(records)
        XCTAssertEqual(ledger.load(now: now).map(\.id), [records[0].id])
    }

    /// A store no app connected, as every other test makes: nothing is written and nothing sent.
    func testAnUnconnectedStoreSaysItCannotSend() async throws {
        let store = SessionStore(provider: nil, persistence: nil)
        store.reportProblemFromHelp()
        let sheet = try XCTUnwrap(store.bugReports.sheet)
        let failed = await reached { sheet.phase == .failed(BugReportNotConnected.sentence) }
        XCTAssertTrue(failed)
        store.bugReports.sheet = nil
    }
}
