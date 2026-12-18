import XCTest
import FleetKit
@testable import FlightDeck

/// Scripts a fleet: activity and refusals are set by the test, every call is logged in order, and
/// waits finish at once with the answer the test chose, so nothing here sleeps.
@MainActor
private final class FakeTowerFleetPort: TowerFleetPort {
    var sessions: [TowerFleetView.Session]
    var calls: [String] = []
    var submits: [(text: String, token: UUID, to: UUID)] = []
    var waits: [(toBe: String, within: Duration)] = []
    var submitResult: SessionStore.PromptDispatch = .sent
    var answerResult: SessionStore.AnswerDispatch = .dispatched
    var interruptResult: String?
    /// What `waitForActivity` reports; when true the session is also made idle.
    var waitSucceeds = true
    var openResult: Result<UUID, TowerRefusal> = .failure(TowerRefusal("nope"))
    var changeHandler: (@MainActor () -> Void)?
    var answers: [(PromptAnswer, String)] = []

    init(_ sessions: [TowerFleetView.Session]) { self.sessions = sessions }

    func view() -> TowerFleetView { TowerFleetView(sessions: sessions) }
    func submit(_ text: String, token: UUID, to id: UUID) -> SessionStore.PromptDispatch {
        calls.append("submit"); submits.append((text, token, id)); return submitResult
    }
    func answer(_ answer: PromptAnswer, call: String, in id: UUID, token: UUID) async -> SessionStore.AnswerDispatch {
        calls.append("answer"); answers.append((answer, call)); return answerResult
    }
    func resolvePlan(_ session: UUID, call: String, approve: Bool, feedback: String?, token: UUID) async -> Bool {
        calls.append("plan"); return true
    }
    func interrupt(_ session: UUID) -> String? { calls.append("interrupt"); return interruptResult }
    func select(_ session: UUID) { calls.append("select") }
    func open(project: String?, agent: String?, name: String?) async -> Result<UUID, TowerRefusal> {
        calls.append("open")
        if case .success(let id) = openResult {
            sessions.append(.init(id: id, handle: "s\(sessions.count + 1)", name: name ?? "New", activity: "idle"))
        }
        return openResult
    }
    func close(_ session: UUID) { calls.append("close") }
    func activity(of id: UUID) -> String? { sessions.first { $0.id == id }?.activity }
    func waitForActivity(_ session: UUID, toBe: String, within: Duration) async -> Bool {
        calls.append("wait"); waits.append((toBe, within))
        if waitSucceeds, let i = sessions.firstIndex(where: { $0.id == session }) { sessions[i].activity = toBe }
        return waitSucceeds
    }
    func onFleetChange(_ handler: @escaping @MainActor () -> Void) { changeHandler = handler }

    func setActivity(_ id: UUID, _ a: String) {
        if let i = sessions.firstIndex(where: { $0.id == id }) { sessions[i].activity = a }
        changeHandler?()
    }
    func remove(_ id: UUID) {
        sessions.removeAll { $0.id == id }
        changeHandler?()
    }
}

@MainActor
final class TowerExecutorTests: XCTestCase {
    private let billing = UUID()
    private let token = UUID()

    private func make(activity: String = "idle") -> (FakeTowerFleetPort, TowerExecutor) {
        let port = FakeTowerFleetPort([.init(id: billing, handle: "s1", name: "Billing", activity: activity)])
        return (port, TowerExecutor(port: port))
    }

    private func prompt(_ mode: TowerPromptMode, _ text: String = "run the tests") -> TowerResolved {
        TowerResolved(action: .prompt(session: "s1", text: text, mode: mode), session: billing)
    }

    /// The next line `news` yields, or nil if it yields none by the time the test looks.
    private func nextNews(_ ex: TowerExecutor) async -> String? {
        var it = ex.news.makeAsyncIterator()
        return await it.next()
    }

    func testPromptNowToABusySessionIsPassedAlong() async {
        let (port, ex) = make(activity: "busy")
        let done = await ex.run(prompt(.now), token: token)
        XCTAssertEqual(done.line, "Passed along to Billing.")
        XCTAssertEqual(done.session, billing)
        XCTAssertEqual(port.submits.first?.text, "run the tests")
    }

    func testPromptNowToAnIdleSessionIsTold() async {
        let (_, ex) = make(activity: "idle")
        let done = await ex.run(prompt(.now), token: token)
        XCTAssertEqual(done.line, "Told Billing.")
    }

    func testRedirectInterruptsWaitsForIdleThenSends() async {
        let (port, ex) = make(activity: "busy")
        let done = await ex.run(prompt(.redirect), token: token)
        XCTAssertEqual(port.calls, ["interrupt", "wait", "submit"])
        XCTAssertEqual(port.waits.first?.toBe, "idle")
        XCTAssertEqual(done.line, "Told Billing.")
    }

    func testRedirectThatNeverGoesIdleSaysSoAndSendsNothing() async {
        let (port, ex) = make(activity: "busy")
        port.waitSucceeds = false
        let done = await ex.run(prompt(.redirect), token: token)
        XCTAssertEqual(port.waits.first?.within, .seconds(10))
        XCTAssertTrue(port.submits.isEmpty)
        XCTAssertEqual(done.line, "Billing didn't stop, so I sent nothing.")
    }

    func testRedirectDoesNotWaitWhenTheInterruptIsRefused() async {
        let (port, ex) = make(activity: "waiting")
        port.interruptResult = "waiting"
        let done = await ex.run(prompt(.redirect), token: token)
        XCTAssertEqual(port.calls, ["interrupt"])
        XCTAssertEqual(done.line, "Billing is waiting on an answer, so I left it alone.")
    }

    func testWaitHoldsUntilTheTurnEndsThenSends() async {
        let (port, ex) = make(activity: "busy")
        let done = await ex.run(prompt(.wait), token: token)
        XCTAssertEqual(done.line, "I'll tell Billing when it finishes.")
        XCTAssertTrue(port.submits.isEmpty)
        XCTAssertEqual(ex.waiting.count, 1)
        XCTAssertEqual(ex.waiting.first?.session, billing)
        XCTAssertEqual(ex.waiting.first?.text, "run the tests")

        port.setActivity(billing, "busy")           // a change that is not the end of the turn
        XCTAssertTrue(port.submits.isEmpty)
        port.setActivity(billing, "idle")
        XCTAssertEqual(port.submits.count, 1)
        XCTAssertEqual(port.submits.first?.token, token)
        XCTAssertTrue(ex.waiting.isEmpty)
    }

    func testWaitToAnIdleSessionSendsAtOnce() async {
        let (port, ex) = make(activity: "idle")
        let done = await ex.run(prompt(.wait), token: token)
        XCTAssertEqual(done.line, "Told Billing.")
        XCTAssertEqual(port.submits.count, 1)
        XCTAssertTrue(ex.waiting.isEmpty)
    }

    func testWaitThatCannotBeDeliveredIsAnnounced() async {
        let (port, ex) = make(activity: "busy")
        _ = await ex.run(prompt(.wait), token: token)
        port.remove(billing)
        XCTAssertTrue(ex.waiting.isEmpty, "a held prompt never lingers or vanishes quietly")
        let line = await nextNews(ex)
        XCTAssertEqual(line, "Billing closed before I could pass on: run the tests")
    }

    func testWaitThatTheSessionRefusesIsAnnounced() async {
        let (port, ex) = make(activity: "busy")
        _ = await ex.run(prompt(.wait), token: token)
        port.submitResult = .notRunning
        port.setActivity(billing, "idle")
        let line = await nextNews(ex)
        XCTAssertEqual(line, "Billing isn't running, so I couldn't pass on: run the tests")
        XCTAssertTrue(ex.waiting.isEmpty)
    }

    func testShutdownWithPromptsWaitingAnnouncesThem() async {
        let (_, ex) = make(activity: "busy")
        _ = await ex.run(prompt(.wait), token: token)
        ex.shutdown()
        XCTAssertTrue(ex.waiting.isEmpty)
        let line = await nextNews(ex)
        XCTAssertEqual(line, "The Mac app closed before I could pass on to Billing: run the tests")
    }

    func testOpenThenNameThenFirstPrompt() async {
        let (port, ex) = make()
        let new = UUID()
        port.openResult = .success(new)
        let step = TowerResolved(action: .open(project: "Billing", agent: nil, name: "Docs", prompt: "start on the docs"))
        let done = await ex.run(step, token: token)
        XCTAssertEqual(port.calls, ["open", "wait", "submit"])
        XCTAssertEqual(port.waits.first?.within, .seconds(30))
        XCTAssertEqual(port.submits.first?.to, new)
        XCTAssertEqual(port.submits.first?.text, "start on the docs")
        XCTAssertEqual(done.session, new)
        XCTAssertEqual(done.line, "Opened Docs and told it.")
    }

    func testOpenWhoseSessionNeverReportsSaysThePromptWasNotSent() async {
        let (port, ex) = make()
        port.openResult = .success(UUID())
        port.waitSucceeds = false
        let step = TowerResolved(action: .open(project: nil, agent: nil, name: "Docs", prompt: "start"))
        let done = await ex.run(step, token: token)
        XCTAssertTrue(port.submits.isEmpty)
        XCTAssertEqual(done.line, "Opened Docs, but I didn't send the prompt.")
    }

    func testOpenWithoutAPromptJustOpens() async {
        let (port, ex) = make()
        port.openResult = .success(UUID())
        let done = await ex.run(TowerResolved(action: .open(project: nil, agent: nil, name: "Docs", prompt: nil)), token: token)
        XCTAssertEqual(port.calls, ["open"])
        XCTAssertEqual(done.line, "Opened Docs.")
    }

    func testAnOpenThatFailsSaysWhy() async {
        let (port, ex) = make()
        port.openResult = .failure(TowerRefusal("I don't know a project called Foo."))
        let done = await ex.run(TowerResolved(action: .open(project: "Foo", agent: nil, name: nil, prompt: "x")), token: token)
        XCTAssertEqual(done.line, "I don't know a project called Foo.")
        XCTAssertTrue(port.submits.isEmpty)
    }

    func testRefusalsAreSpokenPlainly() async {
        let cases: [(SessionStore.PromptDispatch, String)] = [
            (.sent, "Told Billing."),
            (.queued, "Passed along to Billing."),
            (.duplicate, "I already sent that to Billing."),
            (.rejected(.empty), "There was nothing to send."),
            (.rejected(.tooLong), "That's too long to send."),
            (.rejected(.controlCharacters), "I can't send that text."),
            (.unknownSession, "That session is gone."),
            (.unsupportedAgent, "Billing can't take typed prompts."),
            (.notRunning, "Billing isn't running."),
        ]
        for (dispatch, line) in cases {
            let (port, ex) = make(activity: "idle")
            port.submitResult = dispatch
            // A queued prompt reads as passed along even to an idle session: it has not landed.
            let done = await ex.run(prompt(.now), token: UUID())
            XCTAssertEqual(done.line, line, "\(dispatch)")
            if ![.sent, .queued].contains(dispatch) {
                for word in ["Sent", "Told", "Passed along"] { XCTAssertFalse(done.line.contains(word), "\(dispatch)") }
            }
        }

        let answers: [(SessionStore.AnswerDispatch, String)] = [
            (.dispatched, "Answered Billing."),
            (.duplicate, "I already answered Billing."),
            (.unknownSession, "That session is gone."),
            (.unsupportedAgent, "I can't answer for Billing's agent."),
            (.notWaiting, "Billing isn't waiting on anything."),
            (.unanswerable, "Billing's question has to be answered at the Mac."),
            (.promptNameable, "Billing's dialog has to be answered at the Mac."),
            (.unreadableScreen, "I couldn't read Billing's screen. Try again."),
            (.promptChanged, "Billing's question changed. Ask me again."),
        ]
        for (dispatch, line) in answers {
            let (port, ex) = make(activity: "waiting")
            port.answerResult = dispatch
            let step = TowerResolved(action: .allow(session: "s1"), session: billing, call: "c1")
            let done = await ex.run(step, token: UUID())
            XCTAssertEqual(done.line, line, "\(dispatch)")
        }
    }

    func testDuplicateIsNotReportedAsANewSend() async {
        let (port, ex) = make(activity: "idle")
        port.submitResult = .duplicate
        let done = await ex.run(prompt(.now), token: token)
        XCTAssertFalse(done.line.hasPrefix("Told"))
        XCTAssertFalse(done.line.hasPrefix("Passed"))
    }

    func testAnswerMapsTheGatesOneBasedOptionToTheStoresZeroBasedIndex() async {
        let (port, ex) = make(activity: "waiting")
        port.sessions[0].optionLabels = ["Yes", "No"]
        let step = TowerResolved(action: .answer(session: "s1", option: 2, label: nil, text: nil), session: billing, call: "q1")
        let done = await ex.run(step, token: token)
        XCTAssertEqual(port.answers.first?.0, .answers([[AnswerSelection(index: 1, label: "No")]]))
        XCTAssertEqual(port.answers.first?.1, "q1")
        XCTAssertEqual(done.line, "Answered Billing.")
    }

    func testTypedAnswerUsesTheTypeSomethingRow() async {
        let (port, ex) = make(activity: "waiting")
        port.sessions[0].optionLabels = ["Yes", "No"]
        port.sessions[0].optionCount = 2
        let step = TowerResolved(action: .answer(session: "s1", option: nil, label: nil, text: "tomorrow"), session: billing, call: "q1")
        _ = await ex.run(step, token: token)
        XCTAssertEqual(port.answers.first?.0, .answers([[.typed("tomorrow", optionCount: 2)]]))
    }

    func testAllowDenyInterruptSelectAndClose() async {
        let (port, ex) = make(activity: "busy")
        var done = await ex.run(TowerResolved(action: .allow(session: "s1"), session: billing, call: "p"), token: UUID())
        XCTAssertEqual(port.answers.last?.0, .allow)
        XCTAssertEqual(done.line, "Answered Billing.")
        done = await ex.run(TowerResolved(action: .deny(session: "s1"), session: billing, call: "p"), token: UUID())
        XCTAssertEqual(port.answers.last?.0, .deny)
        done = await ex.run(TowerResolved(action: .interrupt(session: "s1"), session: billing), token: UUID())
        XCTAssertEqual(done.line, "Stopped Billing.")
        done = await ex.run(TowerResolved(action: .select(session: "s1"), session: billing), token: UUID())
        XCTAssertEqual(done.line, "Showing Billing.")
        done = await ex.run(TowerResolved(action: .close(session: "s1"), session: billing), token: UUID())
        XCTAssertEqual(done.line, "Closed Billing.")
        XCTAssertEqual(port.calls.suffix(3), ["interrupt", "select", "close"])
    }

    func testPlanApprovalAndSendBack() async {
        let (port, ex) = make(activity: "waiting")
        var done = await ex.run(TowerResolved(action: .approvePlan(session: "s1", feedback: nil), session: billing, call: "pl"), token: UUID())
        XCTAssertEqual(done.line, "Approved Billing's plan.")
        done = await ex.run(TowerResolved(action: .sendBackPlan(session: "s1", feedback: "smaller"), session: billing, call: "pl"), token: UUID())
        XCTAssertEqual(done.line, "Sent Billing's plan back.")
        XCTAssertEqual(port.calls, ["plan", "plan"])
    }

    func testInterruptRefusalIsSpokenPlainly() async {
        let (port, ex) = make(activity: "busy")
        port.interruptResult = "not_busy"
        let done = await ex.run(TowerResolved(action: .interrupt(session: "s1"), session: billing), token: UUID())
        XCTAssertEqual(done.line, "Billing isn't working on anything.")
    }

    func testTwoWaitPromptsToOneSessionInOneRequestAreBothHeldAndDelivered() async {
        let (port, ex) = make(activity: "busy")
        _ = await ex.run(prompt(.wait, "first"), token: token, index: 0)
        _ = await ex.run(prompt(.wait, "second"), token: token, index: 1)
        XCTAssertEqual(ex.waiting.map(\.text), ["first", "second"])
        XCTAssertEqual(Set(ex.waiting.map(\.token)).count, 2)
        port.setActivity(billing, "idle")
        XCTAssertEqual(port.submits.map(\.text), ["first", "second"])
        XCTAssertEqual(Set(port.submits.map(\.token)).count, 2)
    }

    func testResendingTheSameRequestHoldsAndDeliversOnce() async {
        let (port, ex) = make(activity: "busy")
        _ = await ex.run(prompt(.wait), token: token, index: 0)
        _ = await ex.run(prompt(.wait), token: token, index: 0)
        XCTAssertEqual(ex.waiting.count, 1)
        port.setActivity(billing, "idle")
        XCTAssertEqual(port.submits.count, 1)
    }

    func testAHeldPromptTheStoreCallsDuplicateIsAnnounced() async {
        let (port, ex) = make(activity: "busy")
        _ = await ex.run(prompt(.wait), token: token)
        port.submitResult = .duplicate
        port.setActivity(billing, "idle")
        let line = await nextNews(ex)
        XCTAssertEqual(line, "Billing had already taken that message, so I couldn't pass on: run the tests")
    }

    func testRedirectWhoseInterruptFindsItIdleAlreadySends() async {
        let (port, ex) = make(activity: "busy")
        port.interruptResult = "not_busy"
        let done = await ex.run(prompt(.redirect), token: token)
        XCTAssertEqual(port.calls, ["interrupt", "submit"])
        XCTAssertEqual(done.line, "Told Billing.")
    }
}
