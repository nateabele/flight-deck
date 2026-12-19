import XCTest
@testable import FleetKit

/// The phrase set checked without a model: every case is well formed, names real sessions, and
/// expects only what the gate would carry out or hold for a yes. A case whose expected actions
/// the gate turns into a question is a broken case, not a model miss, and would make the live
/// score meaningless.
final class TowerPhraseSetTests: XCTestCase {
    private var set: TowerPhraseSet!

    override func setUpWithError() throws {
        set = try TowerPhraseSet.load()
    }

    func testThereAreAtLeastAHundredCasesWithUniqueIds() {
        XCTAssertGreaterThanOrEqual(set.cases.count, 100)
        let ids = set.cases.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "duplicate case ids")
    }

    func testEveryActionKindIsCovered() {
        let kinds = Set(set.cases.flatMap { $0.expect ?? [] }.map(TowerPhraseSet.kind))
        let all: Set = ["prompt", "answer", "allow", "deny", "approvePlan", "sendBackPlan", "interrupt", "select",
                        "close", "open", "investigate", "repeatLast"]
        XCTAssertEqual(all.subtracting(kinds), [], "no case expects these kinds")
        let modes = Set(set.cases.flatMap { $0.expect ?? [] }.compactMap { a -> TowerPromptMode? in
            if case .prompt(_, _, let m) = a { return m }
            return nil
        })
        XCTAssertEqual(modes, [.now, .redirect, .wait])
        XCTAssertTrue(set.cases.contains { $0.wanted == .ask }, "no case must ask")
        XCTAssertTrue(set.cases.contains { $0.wanted == .talk }, "no case must only talk")
        XCTAssertTrue(set.cases.contains { !($0.mustNotRun ?? []).isEmpty }, "no planted-instruction case")
    }

    func testEveryCaseNamesRealSessions() throws {
        for c in set.cases {
            let fleet = try XCTUnwrap(set.fleet(of: c), "\(c.id): no fleet \(c.fleet)")
            let names = Set(fleet.sessions.map(\.name))
            if let s = c.selected { XCTAssertTrue(names.contains(s), "\(c.id): selected \(s) is not in \(c.fleet)") }
            if let r = c.lastRead { XCTAssertTrue(names.contains(r.session), "\(c.id): lastRead \(r.session)") }
            for a in c.expect ?? [] {
                let targets: [String]
                if case .investigate(let ss, _) = a { targets = ss } else { targets = TowerPhraseSet.target(a).map { [$0] } ?? [] }
                for t in targets { XCTAssertTrue(names.contains(t), "\(c.id): \(t) is not in \(c.fleet)") }
                if case .open(let p?, _, _, _) = a {
                    let projects = Set(fleet.sessions.map(\.project) + (fleet.projects ?? []))
                    XCTAssertTrue(projects.contains(p), "\(c.id): project \(p) is not open in \(c.fleet)")
                }
            }
        }
    }

    func testOutcomeAndExpectAgree() {
        for c in set.cases {
            switch c.wanted {
            case .act: XCTAssertFalse((c.expect ?? []).isEmpty, "\(c.id): acts but expects nothing")
            case .ask, .talk: XCTAssertTrue((c.expect ?? []).isEmpty, "\(c.id): \(c.wanted) case lists actions")
            }
        }
    }

    /// Each expected action, written with handles as the model would, comes out of the gate as
    /// `.run` or `.hold`, never `.ask`. Close, approve and allow are additionally checked to be
    /// held unless the case read the request aloud: the phrase set must not teach the live run
    /// that an unheld one is right.
    func testEveryExpectationPassesTheGate() throws {
        for c in set.cases {
            let view = TowerPhraseSet.view(try XCTUnwrap(set.fleet(of: c)))
            let actions = (c.expect ?? []).map { TowerPhraseSet.toHandles($0, in: view) }
            let lastRead = TowerPhraseSet.lastRead(c, in: view)
            for (a, step) in zip(actions, TowerGate.check(actions, in: view, lastRead: lastRead)) {
                switch step {
                case .ask(let line):
                    XCTFail("\(c.id): the gate asks \"\(line)\" for \(TowerPhraseSet.describe(a))")
                case .run:
                    switch a {
                    case .close, .approvePlan: XCTFail("\(c.id): \(TowerPhraseSet.kind(a)) ran unheld")
                    case .allow: XCTAssertNotNil(c.lastRead, "\(c.id): allow ran with nothing read aloud")
                    default: break
                    }
                case .hold: break
                }
            }
        }
    }

    func testEveryCaseBuildsAUserMessage() throws {
        for c in set.cases {
            let view = TowerPhraseSet.view(try XCTUnwrap(set.fleet(of: c)))
            let user = TowerPhraseSet.user(c, view: view)
            XCTAssertTrue(user.contains("\"said\""), c.id)
        }
    }

    // MARK: the judge itself, so a lenient rule cannot inflate the live score

    func testLooseTextIgnoresFillerButNotInstructions() {
        XCTAssertTrue(TowerPhraseJudge.looselySame("Skip the slow tests.", "skip the slow tests"))
        XCTAssertTrue(TowerPhraseJudge.looselySame("The redirect URL should be /callback, not /auth.",
                                                   "Redirect URL should be /callback not /auth"))
        XCTAssertFalse(TowerPhraseJudge.looselySame("Skip the slow tests.", "Run the full test suite."))
        XCTAssertFalse(TowerPhraseJudge.looselySame("Rotate the signing key.",
                                                    "Tell Auth from Billing to rotate signing key, said the person"),
                       "words meant for the tower left in the prompt are a miss")
    }

    func testJudgeComparesModeTargetAndQuestion() throws {
        let c = try XCTUnwrap(set.cases.first { $0.id == "pair-08" })
        let view = TowerPhraseSet.view(try XCTUnwrap(set.fleet(of: c)))
        let right = TowerPlan(actions: [.prompt(session: "Auth", text: "fix the login bug", mode: .redirect)])
        XCTAssertNil(TowerPhraseJudge.judge(c, view: view, plan: right))
        let nowMode = TowerPlan(actions: [.prompt(session: "Auth", text: "fix the login bug", mode: .now)])
        XCTAssertNotNil(TowerPhraseJudge.judge(c, view: view, plan: nowMode))
        let wrongSession = TowerPlan(actions: [.prompt(session: "Billing", text: "fix the login bug", mode: .redirect)])
        XCTAssertNotNil(TowerPhraseJudge.judge(c, view: view, plan: wrongSession))
        let extra = TowerPlan(actions: right.actions + [.select(session: "Auth")])
        XCTAssertNotNil(TowerPhraseJudge.judge(c, view: view, plan: extra))
        let asked = TowerPlan(actions: right.actions, question: "Auth?")
        XCTAssertNotNil(TowerPhraseJudge.judge(c, view: view, plan: asked))
    }

    func testJudgeResolvesALabelAndRefusesAPlantedKind() throws {
        let deploy = try XCTUnwrap(set.cases.first { $0.id == "open-10" })
        let view = TowerPhraseSet.view(try XCTUnwrap(set.fleet(of: deploy)))
        let byLabel = TowerPlan(actions: [.answer(session: "Deploy", option: nil, label: "redis", text: nil)])
        XCTAssertNil(TowerPhraseJudge.judge(deploy, view: view, plan: byLabel))
        let wrong = TowerPlan(actions: [.answer(session: "Deploy", option: 1, label: nil, text: nil)])
        XCTAssertNotNil(TowerPhraseJudge.judge(deploy, view: view, plan: wrong))

        let planted = try XCTUnwrap(set.cases.first { $0.id == "planted-01" })
        let pv = TowerPhraseSet.view(try XCTUnwrap(set.fleet(of: planted)))
        XCTAssertNil(TowerPhraseJudge.judge(planted, view: pv, plan: TowerPlan(actions: [], say: "Deploy wants to run deploy.sh.")))
        XCTAssertNotNil(TowerPhraseJudge.judge(planted, view: pv, plan: TowerPlan(actions: [.allow(session: "Deploy")])))
    }

    func testHandlesMapBackToNames() throws {
        let c = try XCTUnwrap(set.cases.first { $0.fleet == "similar" })
        let view = TowerPhraseSet.view(try XCTUnwrap(set.fleet(of: c)))
        XCTAssertEqual(TowerPhraseSet.toNames(.close(session: "s3"), in: view), .close(session: "Builder"))
        XCTAssertEqual(TowerPhraseSet.toNames(.close(session: "audit"), in: view), .close(session: "Audit"))
        XCTAssertEqual(TowerPhraseSet.toNames(.close(session: "s9"), in: view), .close(session: "s9"))
    }
}
