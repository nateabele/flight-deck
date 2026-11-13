import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// grok's folder-trust screen, against the real capture from grok 1.0.30
/// (`Fixtures/Grok/folder-trust.captured.txt`): the reader, and the store's half — the tab
/// reports `waiting`, offers the card, and is answered by the key each row prints.
///
/// The capture shows NO cursor, and in a pty `y`, Return and Down+Return all trusted the folder
/// while `n` quit (`folder-trust.captured.provenance.json`), so every answer here is asserted to
/// be exactly one key and no arrow, no Return.
@MainActor
final class GrokFolderTrustTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 2_000_000)

    private func trust() throws -> String { try GrokScreenTests.screen("folder-trust.captured") }

    private func makeStore(agent: AgentID = .grok) -> (SessionStore, SpyInjector, UUID) {
        let store = SessionStore(provider: nil, persistence: nil)
        store.now = { [weak self] in self?.clock ?? Date() }
        store.openPromptProbe = { _ in .failure("prompt_changed") }
        store.answerAbortSink = { _ in }
        store.promptLifecycleSink = { _ in }
        let spy = SpyInjector()
        store.injectorOverride = spy
        store.injectionSettle = { $0() }
        let session = store.newSession(in: URL(fileURLWithPath: "/w/alpha"), agent: agent)
        return (store, spy, session.id)
    }

    /// A grok tab on the trust screen, after the tick that notices it, and the call it offered.
    private func offered() throws -> (SessionStore, SpyInjector, UUID, String) {
        let (store, spy, id) = makeStore()
        spy.viewportOverride = try trust()
        store.maintenanceTickForTesting()
        let call = try XCTUnwrap(store.openPromptCalls[id], "the screen must have been offered")
        return (store, spy, id, call)
    }

    // MARK: Reader

    func testTheCapturedScreenReadsAsTwoRowsWithTheirKeysAndTheFolder() throws {
        let screen = try XCTUnwrap(GrokScreen.folderTrust(inViewport: trust()))
        XCTAssertEqual(screen.folder, "/Users/me/gt-a")
        XCTAssertEqual(screen.rows, ["Yes, proceed", "No, quit"])
        XCTAssertEqual(screen.keys, ["y", "n"])
        XCTAssertEqual(screen.declineRow, 1)
        guard case .question(let call, let questions) = screen.prompt else { return XCTFail("a question card") }
        XCTAssertTrue(ScreenPromptID.isMenu(call))
        XCTAssertEqual(questions[0].options.map(\.label), ["Yes, proceed", "No, quit"])
        XCTAssertTrue(questions[0].question.contains("/Users/me/gt-a"))
    }

    func testOtherGrokScreensAreNotTheTrustScreen() throws {
        for name in ["tui-idle.synthetic", "tui-busy.synthetic", "permission-write.synthetic",
                     "question.synthetic", "shell-prompt.synthetic"] {
            XCTAssertNil(GrokScreen.folderTrust(inViewport: try GrokScreenTests.screen(name)), name)
        }
    }

    func testAHeaderAloneOrOneRowOrARepeatedKeyReadsNothing() throws {
        let lines = try trust().components(separatedBy: "\n")
        let noRows = lines.filter { !$0.contains("Yes, proceed") && !$0.contains("No, quit") }
        XCTAssertNil(GrokScreen.folderTrust(inViewport: noRows.joined(separator: "\n")))
        let oneRow = lines.filter { !$0.contains("No, quit") }
        XCTAssertNil(GrokScreen.folderTrust(inViewport: oneRow.joined(separator: "\n")))
        let sameKey = lines.map { $0.contains("No, quit") ? $0.replacingOccurrences(of: " n", with: " y") : $0 }
        XCTAssertNil(GrokScreen.folderTrust(inViewport: sameKey.joined(separator: "\n")))
    }

    /// Scrollback quoting the screen above a live composer is not a screen to answer.
    func testTheScreenAboveAComposerIsScrollback() throws {
        let composer = try GrokScreenTests.screen("tui-idle.synthetic")
        XCTAssertNil(GrokScreen.folderTrust(inViewport: try trust() + "\n" + composer))
    }

    func testClaudeStillReadsItsOwnTrustScreenThroughItsAdapter() throws {
        let screen = try TimelineFixtureTests.text("workspace-trust-310.captured", in: "Claude")
        let read = try XCTUnwrap(AgentID.claude.trustScreen?.read(inViewport: screen))
        XCTAssertEqual(read.rows, ["No, exit", "Yes, I trust this folder"])
        XCTAssertNil(read.keys, "claude is answered by cursor, as before")
        XCTAssertNil(AgentID.codex.trustScreen)
    }

    // MARK: Store

    func testAGrokTabOnTheTrustScreenIsWaitingForFolderTrustWithACard() throws {
        let (store, _, id, call) = try offered()
        XCTAssertEqual(store.status(for: id)?.activity, .waiting)
        XCTAssertEqual(store.status(for: id)?.waitingFor, "folder trust")
        XCTAssertTrue(ScreenPromptID.isScreenDerived(call))
        guard case .question(_, let questions)? = store.openPromptOffers[id] else {
            return XCTFail("expected a question offer")
        }
        XCTAssertEqual(questions[0].options.map(\.label), ["Yes, proceed", "No, quit"])
    }

    func testAGrokTabOnAnOrdinaryScreenStaysIdle() throws {
        let (store, spy, id) = makeStore()
        spy.viewportOverride = try GrokScreenTests.screen("tui-idle.synthetic")
        store.maintenanceTickForTesting()
        XCTAssertNotEqual(store.status(for: id)?.activity, .waiting)
        XCTAssertNil(store.openPromptCalls[id])
    }

    func testTheStatusReturnsToIdleOnceTheScreenIsGone() throws {
        let (store, spy, id, _) = try offered()
        spy.viewportOverride = try GrokScreenTests.screen("tui-idle.synthetic")
        store.maintenanceTickForTesting()
        XCTAssertEqual(store.status(for: id)?.activity, .idle)
        XCTAssertNil(store.openPromptCalls[id])
    }

    func testYesPressesTheYKeyAndNothingElse() throws {
        let (store, spy, id, call) = try offered()
        spy.events.removeAll()
        let outcome = store.answerScreenPrompt(call, with: .option(index: 0, label: "Yes, proceed"),
                                               in: id, token: UUID())
        XCTAssertEqual(outcome, .dispatched)
        XCTAssertEqual(spy.events, [.key("y")])
    }

    func testTheSelectionsShapeTheCLISendsAnswersTheSameWay() throws {
        let (store, spy, id, call) = try offered()
        spy.events.removeAll()
        let pick = AnswerSelection(index: 0, label: "Yes, proceed", text: nil)
        let outcome = store.answerScreenPrompt(call, with: .answers([[pick]]), in: id, token: UUID())
        XCTAssertEqual(outcome, .dispatched)
        XCTAssertEqual(spy.events, [.key("y")])
    }

    func testNoPressesTheNKey() throws {
        let (store, spy, id, call) = try offered()
        spy.events.removeAll()
        _ = store.answerScreenPrompt(call, with: .option(index: 1, label: "No, quit"), in: id, token: UUID())
        XCTAssertEqual(spy.events, [.key("n")])
    }

    func testDenyDeclinesWithTheNKeyNotControlC() throws {
        let (store, spy, id, call) = try offered()
        spy.events.removeAll()
        XCTAssertEqual(store.answerScreenPrompt(call, with: .deny, in: id, token: UUID()), .dispatched)
        XCTAssertEqual(spy.events, [.key("n")])
    }

    func testARowLabelThePhoneGotWrongPressesNothing() throws {
        let (store, spy, id, call) = try offered()
        spy.events.removeAll()
        let outcome = store.answerScreenPrompt(call, with: .option(index: 0, label: "No, quit"),
                                               in: id, token: UUID())
        XCTAssertEqual(outcome, .unreadableScreen)
        XCTAssertEqual(spy.events, [])
    }

    func testAScreenThatMovedOnPressesNothing() throws {
        let (store, spy, id, call) = try offered()
        spy.viewportOverride = try GrokScreenTests.screen("tui-idle.synthetic")
        spy.events.removeAll()
        let outcome = store.answerScreenPrompt(call, with: .option(index: 0, label: "Yes, proceed"),
                                               in: id, token: UUID())
        XCTAssertEqual(outcome, .promptChanged)
        XCTAssertEqual(spy.events, [])
    }

    func testAReplayedTokenIsNotPressedTwice() throws {
        let (store, spy, id, call) = try offered()
        spy.events.removeAll()
        let token = UUID()
        _ = store.answerScreenPrompt(call, with: .option(index: 0, label: "Yes, proceed"), in: id, token: token)
        XCTAssertEqual(store.answerScreenPrompt(call, with: .option(index: 0, label: "Yes, proceed"),
                                                in: id, token: token), .duplicate)
        XCTAssertEqual(spy.events, [.key("y")])
    }
}
