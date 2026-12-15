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

    private func desk() -> BugReportDesk {
        let desk = BugReportDesk(defaults: defaults)
        desk.connect(ledger: BugReportLedger(url: file), collector: collector, sender: sender)
        return desk
    }

    private func asked(_ area: String = "tabs", title: String = "t", kind: String = "bug") -> WireBugReportDraft {
        WireBugReportDraft(kind: kind, area: area, title: title, description: "d")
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
        XCTAssertNotEqual(try desk.open(asked(), opener: other).get().id, first.id)
        XCTAssertEqual(desk.waitingCount, 3)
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
        XCTAssertEqual(try desk.status(id, opener: tab).get(), WireBugReport(id: id, state: "sent", reference: "FD-ABC123"))
        XCTAssertEqual(try desk.status(id, opener: nil).get().reference, "FD-ABC123")
        XCTAssertEqual(refusal(desk.status(id, opener: other)), "unknown_report")
        XCTAssertNil(desk.records.first?.text, "the text is not kept once it is sent")
        sheet.done()
        XCTAssertNil(desk.sheet)
        XCTAssertEqual(try desk.open(asked(), opener: tab).get().reference, "FD-ABC123", "the same area is the same report")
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
