import FleetKit
import XCTest
@testable import FlightDeckCLI

/// `flightdeck tower`: what it takes, what it asks the app, and what it prints.
@MainActor
final class TowerCLITests: XCTestCase {
    private let tab = UUID(), billing = UUID()
    private var out: [String] = [], err: [String] = [], code: Int32?
    private var held: [CLIRunner] = []

    private func run(_ args: String..., isTTY: Bool = true) throws -> FakeTransport {
        out = []; err = []; code = nil
        let t = FakeTransport()
        let runner = CLIRunner(invocation: try CLIArguments.parse(args), transport: t,
                               context: CLIContext(selfID: tab, cwd: "/w/a", json: false, isTTY: isTTY),
                               out: { self.out.append($0) }, err: { self.err.append($0) },
                               finish: { self.code = $0 }, schedule: { _, _ in })
        held.append(runner)
        runner.run()
        t.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: [
            WireProject(id: UUID(), name: "a", path: "/w/a", sessions: [WireSession(id: billing, title: "Billing", agent: "claude", activity: "idle")]),
        ]), reason: .initial))
        return t
    }

    private func sent(_ t: FakeTransport) -> (Int, TowerRequest)? {
        guard case .req(let cid, .tower(let request)) = t.sent.last else { return nil }
        return (cid, request)
    }

    func testParsesWordsSessionAndYes() throws {
        XCTAssertEqual(try CLIArguments.parse(["tower", "--", "tell billing to run the tests"]).command,
                       .tower(text: "tell billing to run the tests", session: nil, yes: false))
        XCTAssertEqual(try CLIArguments.parse(["tower", "--session", "Billing", "--", "close", "it"]).command,
                       .tower(text: "close it", session: "Billing", yes: false))
        XCTAssertEqual(try CLIArguments.parse(["tower", "--yes"]).command, .tower(text: nil, session: nil, yes: true))
    }

    func testMistakesAreNamed() {
        for bad in [["tower"], ["tower", "--yes", "--", "close billing"], ["tower", "--bogus", "--", "x"], ["tower", "--session"], ["tower", "--yes", "--session", "Billing"]] {
            XCTAssertThrowsError(try CLIArguments.parse(bad), "\(bad)")
        }
    }

    func testSendsTheWordsWithAFreshTokenAndNoSelectionOfItsOwn() throws {
        let t = try run("tower", "--", "tell billing to run the tests")
        guard let (_, request) = sent(t) else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(request.text, "tell billing to run the tests")
        XCTAssertNil(request.selected, "no --session: the app's own selection decides")
        XCTAssertNil(request.confirm)
        let again = try run("tower", "--", "tell billing to run the tests")
        XCTAssertNotEqual(sent(again)?.1.token, request.token)
    }

    func testSessionIsResolvedLikeAnyOtherVerb() throws {
        let t = try run("tower", "--session", "Billing", "--", "run the tests")
        XCTAssertEqual(sent(t)?.1.selected, billing)
        let missing = try run("tower", "--session", "Nope", "--", "run the tests")
        XCTAssertNil(sent(missing))
        XCTAssertEqual(code, 2)
    }

    func testYesConfirmsTheLatestPending() throws {
        let t = try run("tower", "--yes")
        guard let (cid, request) = sent(t) else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(request.confirm, TowerRequest.latestPending)
        t.push(.towerReply(cid: cid, TowerReply(say: "Closed Billing.", done: [TowerDone(session: billing, line: "Closed Billing.")])))
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out.first, "Closed Billing.")
    }

    func testPrintsSayThenWhatWasDoneThenWhatWaits() throws {
        let t = try run("tower", "--", "tell billing to run the tests and close auth")
        guard let (cid, _) = sent(t) else { return XCTFail("\(t.sent)") }
        t.push(.towerReply(cid: cid, TowerReply(
            say: "Told Billing. Close Auth?",
            done: [TowerDone(session: billing, line: "Told Billing.")],
            pending: TowerPending(id: UUID(), session: UUID(), line: "Close Auth?"))))
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, ["Told Billing. Close Auth?", "done: Told Billing.",
                             "waiting for a yes: Close Auth? (flightdeck tower --yes)"])
    }

    func testAScriptGetsTheReplyAsJSON() throws {
        let t = try run("tower", "--", "show billing", isTTY: false)
        guard let (cid, _) = sent(t) else { return XCTFail("\(t.sent)") }
        let reply = TowerReply(say: "Showing Billing.", done: [TowerDone(session: billing, line: "Showing Billing.")])
        t.push(.towerReply(cid: cid, reply))
        XCTAssertEqual(try JSONDecoder().decode(TowerReply.self, from: Data(out[0].utf8)), reply)
    }

    func testAnUnreachableModelExitsThree() throws {
        let t = try run("tower", "--", "show billing")
        guard let (cid, _) = sent(t) else { return XCTFail("\(t.sent)") }
        t.push(.towerReply(cid: cid, TowerReply(say: "I can't reach the tower model. Try again, or use the screen.",
                                                errorCode: "model_unavailable")))
        XCTAssertEqual(code, 3)
        XCTAssertEqual(out, ["I can't reach the tower model. Try again, or use the screen."])
    }

    func testAnUnreadableAnswerExitsOne() throws {
        let t = try run("tower", "--", "show billing")
        guard let (cid, _) = sent(t) else { return XCTFail("\(t.sent)") }
        t.push(.towerReply(cid: cid, TowerReply(say: "I couldn't read the tower model's answer.", errorCode: "bad_reply")))
        XCTAssertEqual(code, 1)
    }

    func testABusyTowerExitsOne() throws {
        let t = try run("tower", "--", "show billing")
        guard let (cid, _) = sent(t) else { return XCTFail("\(t.sent)") }
        t.push(.towerReply(cid: cid, TowerReply(say: "I'm still on the last one.", errorCode: "busy")))
        XCTAssertEqual(code, 1)
    }
}
