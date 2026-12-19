import XCTest
@testable import FleetKit

final class TowerGateTests: XCTestCase {
    private let billing = UUID(), build = UUID(), auth = UUID()

    private func session(_ id: UUID, _ handle: String, _ name: String, activity: String = "busy",
                         openCall: String? = nil, options: [String] = [], typed: Bool = false,
                         permission: Bool = false, plan: String? = nil,
                         summary: String? = nil) -> TowerFleetView.Session {
        TowerFleetView.Session(id: id, handle: handle, name: name, activity: activity, openCall: openCall,
                               optionCount: options.isEmpty ? nil : options.count, optionLabels: options,
                               acceptsTyped: typed, isPermission: permission, planCall: plan,
                               requestSummary: summary)
    }

    private var view: TowerFleetView {
        TowerFleetView(sessions: [
            session(billing, "s1", "Billing", activity: "waiting", openCall: "q1",
                    options: ["Postgres", "Redis", "SQLite"], plan: "p1"),
            session(build, "s2", "Build", activity: "idle"),
            session(auth, "s3", "Auth", activity: "waiting", openCall: "perm1", permission: true,
                    summary: "run git push"),
        ])
    }

    private func one(_ a: TowerAction, view v: TowerFleetView? = nil, lastRead: TowerReadRef? = nil) -> TowerStep {
        TowerGate.check([a], in: v ?? view, lastRead: lastRead)[0]
    }

    func testUnknownHandleBecomesAQuestionNamingTheClosest() {
        let two = TowerFleetView(sessions: [session(billing, "s1", "Billing"), session(build, "s2", "Build")])
        XCTAssertEqual(one(.close(session: "s9"), view: two), .ask("Billing or Build?"))
        let single = TowerFleetView(sessions: [session(billing, "s1", "Billing")])
        XCTAssertEqual(one(.close(session: "s9"), view: single), .ask("Did you mean Billing?"))
        XCTAssertEqual(one(.close(session: "s9"), view: TowerFleetView(sessions: [])), .ask("Which session?"))
    }

    func testNameIsAcceptedInPlaceOfHandle() {
        guard case .hold(let r, _) = one(.close(session: "billing")) else { return XCTFail() }
        XCTAssertEqual(r.session, billing)
    }

    func testOptionOutOfRangeBecomesAQuestion() {
        let step = one(.answer(session: "s1", option: 4, label: nil, text: nil))
        XCTAssertEqual(step, .ask("Billing has 3 options: Postgres, Redis, SQLite. Which one?"))
    }

    func testLabelPicksTheOption() {
        guard case .run(let r) = one(.answer(session: "s1", option: nil, label: "redis", text: nil)) else {
            return XCTFail()
        }
        XCTAssertEqual(r.action, .answer(session: "s1", option: 2, label: "redis", text: nil))
        XCTAssertEqual(r.call, "q1")
        guard case .ask = one(.answer(session: "s1", option: nil, label: "the second one", text: nil)) else {
            return XCTFail("a paraphrase must not be guessed")
        }
    }

    func testValidOptionRuns() {
        guard case .run(let r) = one(.answer(session: "s1", option: 3, label: nil, text: nil)) else { return XCTFail() }
        XCTAssertEqual(r.session, billing)
    }

    func testFreeTextOnlyWhereTypedAnswersWork() {
        guard case .ask(let line) = one(.answer(session: "s1", option: nil, label: nil, text: "Mongo")) else {
            return XCTFail()
        }
        XCTAssertTrue(line.contains("Postgres, Redis, SQLite"))
        let typedView = TowerFleetView(sessions: [session(billing, "s1", "Billing", activity: "waiting",
                                                          openCall: "q1", options: ["A", "B"], typed: true)])
        guard case .run = one(.answer(session: "s1", option: nil, label: nil, text: "Mongo"), view: typedView) else {
            return XCTFail()
        }
    }

    /// The final review's F6: the Mac's port reports `optionCount = 0` for a dialog no spoken
    /// option can answer (several questions, a multi-select). The person is sent to the Mac, not
    /// asked to pick from zero options.
    func testADialogWithNoSpeakableOptionsIsAnsweredAtTheMac() {
        var s = session(billing, "s1", "Billing", activity: "waiting", openCall: "q1")
        s.optionCount = 0
        let v = TowerFleetView(sessions: [s])
        let line = TowerStep.ask("Billing's question has to be answered at the Mac.")
        XCTAssertEqual(one(.answer(session: "s1", option: 1, label: nil, text: nil), view: v), line)
        XCTAssertEqual(one(.answer(session: "s1", option: nil, label: nil, text: "yes"), view: v), line)
        XCTAssertEqual(one(.answer(session: "s1", option: nil, label: "Postgres", text: nil), view: v), line)
    }

    func testAnswerWithNoQuestionOpenIsAQuestion() {
        XCTAssertEqual(one(.answer(session: "s2", option: 1, label: nil, text: nil)),
                       .ask("Build isn't asking anything."))
    }

    func testCloseApproveAndAllowAreHeld() {
        XCTAssertEqual(holdLine(one(.close(session: "s1"))), "Close Billing?")
        XCTAssertEqual(holdLine(one(.approvePlan(session: "s1", feedback: nil))), "Approve Billing's plan?")
        XCTAssertEqual(holdLine(one(.allow(session: "s3"))), "Allow Auth to run git push?")
    }

    func testAllowWithoutSummaryUsesTheGenericLine() {
        let v = TowerFleetView(sessions: [session(auth, "s3", "Auth", activity: "waiting", openCall: "p",
                                                  permission: true)])
        XCTAssertEqual(holdLine(one(.allow(session: "s3"), view: v)), "Allow Auth's request?")
    }

    func testAllowOfTheRequestJustReadRunsAtOnce() {
        let read = TowerReadRef(session: auth, callID: "perm1")
        guard case .run(let r) = one(.allow(session: "s3"), lastRead: read) else { return XCTFail() }
        XCTAssertEqual(r.call, "perm1")
    }

    func testAllowAfterTheRequestChangedIsHeldWithTheNewOne() {
        let read = TowerReadRef(session: auth, callID: "old")
        XCTAssertEqual(holdLine(one(.allow(session: "s3"), lastRead: read)), "Allow Auth to run git push?")
    }

    func testClosePlanApproveNeverRunOnReadAlone() {
        let read = TowerReadRef(session: billing, callID: "p1")
        XCTAssertNotNil(holdLine(one(.approvePlan(session: "s1", feedback: nil), lastRead: read)))
        XCTAssertNotNil(holdLine(one(.close(session: "s1"), lastRead: read)))
    }

    func testConfirmRunsWhenNothingChanged() {
        guard case .hold(let held, _) = one(.allow(session: "s3")) else { return XCTFail() }
        guard case .run = TowerGate.confirm(held, in: view) else { return XCTFail() }
    }

    func testConfirmRefusesAStaleHold() {
        guard case .hold(let held, _) = one(.allow(session: "s3")) else { return XCTFail() }
        let changed = TowerFleetView(sessions: [session(auth, "s3", "Auth", activity: "waiting", openCall: "perm2",
                                                        permission: true, summary: "run rm -rf build")])
        guard case .hold(let again, let line) = TowerGate.confirm(held, in: changed) else {
            return XCTFail("a stale yes must not run")
        }
        XCTAssertEqual(again.call, "perm2")
        XCTAssertEqual(line, "Allow Auth to run rm -rf build?")
    }

    func testConfirmOfCloseWorksWhileSessionExists() {
        guard case .hold(let held, _) = one(.close(session: "s2")) else { return XCTFail() }
        guard case .run = TowerGate.confirm(held, in: view) else { return XCTFail() }
        let gone = TowerFleetView(sessions: [])
        guard case .ask = TowerGate.confirm(held, in: gone) else { return XCTFail() }
    }

    func testInterruptOnAnIdleSessionIsAQuestionNotAKey() {
        XCTAssertEqual(one(.interrupt(session: "s2")), .ask("Build isn't working on anything."))
        guard case .run = one(.interrupt(session: "s1")) else { return XCTFail() }
    }

    func testAllowWithNoPermissionOpenIsAQuestion() {
        guard case .ask = one(.allow(session: "s2")) else { return XCTFail() }
        guard case .ask = one(.allow(session: "s1")) else { return XCTFail("a question is not a permission") }
    }

    func testApprovePlanWithNoPlanOpenIsAQuestion() {
        XCTAssertEqual(one(.approvePlan(session: "s2", feedback: nil)), .ask("Build has no plan waiting."))
    }

    func testOneBadActionDoesNotBlockTheOthers() {
        let steps = TowerGate.check([.select(session: "s1"), .select(session: "s9")], in: view, lastRead: nil)
        guard case .run = steps[0], case .ask = steps[1] else { return XCTFail("\(steps)") }
    }

    func testSessionlessAndInvestigateAndPrompt() {
        guard case .run(let r) = one(.open(project: nil, agent: nil, name: nil, prompt: nil)) else { return XCTFail() }
        XCTAssertNil(r.session)
        guard case .run = one(.repeatLast) else { return XCTFail() }
        guard case .run = one(.prompt(session: "s2", text: "hi", mode: .now)) else { return XCTFail() }
        guard case .run = one(.investigate(sessions: ["s1", "s2"], question: "q")) else { return XCTFail() }
        guard case .ask = one(.investigate(sessions: ["s1", "s9"], question: "q")) else { return XCTFail() }
    }

    func testMisheardNameOffersTheNearestSessionsNotTheFirstTwo() {
        let fleet = TowerFleetView(sessions: [
            session(UUID(), "s1", "Auth"), session(billing, "s2", "Billing"),
            session(build, "s3", "Build"), session(UUID(), "s4", "Audit"),
        ])
        XCTAssertEqual(one(.close(session: "bill in"), view: fleet), .ask("Billing or Build?"))
        XCTAssertEqual(one(.close(session: "s9"), view: fleet), .ask("Auth or Billing?"))
        XCTAssertEqual(one(.close(session: "billing"), view: fleet).isAsk, false)
    }

    func testConfirmOfApprovePlanWhosePlanChangedIsReheld() {
        guard case .hold(let held, _) = one(.approvePlan(session: "s1", feedback: nil)) else { return XCTFail() }
        let changed = TowerFleetView(sessions: [session(billing, "s1", "Billing", activity: "waiting",
                                                        openCall: "p2", plan: "p2")])
        guard case .hold(let again, let line) = TowerGate.confirm(held, in: changed) else {
            return XCTFail("a stale plan approval must not run")
        }
        XCTAssertEqual(again.call, "p2")
        XCTAssertEqual(line, "Approve Billing's plan?")
    }

    func testConfirmOfAllowWhosePermissionWasResolvedIsAQuestion() {
        guard case .hold(let held, _) = one(.allow(session: "s3")) else { return XCTFail() }
        let resolved = TowerFleetView(sessions: [session(auth, "s3", "Auth", activity: "busy")])
        guard case .ask = TowerGate.confirm(held, in: resolved) else { return XCTFail("must not run") }
    }

    func testAnswerOnAPlanOnlySessionAsksRatherThanRuns() {
        let v = TowerFleetView(sessions: [session(billing, "s1", "Billing", activity: "waiting", plan: "p1")])
        XCTAssertEqual(one(.answer(session: "s1", option: 1, label: nil, text: nil), view: v),
                       .ask("Billing isn't asking anything."))
    }

    private func holdLine(_ s: TowerStep) -> String? {
        if case .hold(_, let line) = s { return line }
        return nil
    }
}

private extension TowerStep {
    var isAsk: Bool { if case .ask = self { return true }; return false }
}
