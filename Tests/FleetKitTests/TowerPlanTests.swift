import XCTest
@testable import FleetKit

final class TowerPlanTests: XCTestCase {
    private func plan(_ json: String) throws -> TowerPlan {
        try TowerPlan.decode(Data(json.utf8))
    }
    private func action(_ json: String) throws -> TowerAction {
        let p = try plan(#"{"actions":[\#(json)]}"#)
        XCTAssertEqual(p.actions.count, 1)
        return p.actions[0]
    }

    func testDecodesEveryActionKind() throws {
        XCTAssertEqual(try action(#"{"kind":"prompt","session":"s2","text":"go","mode":"redirect"}"#),
                       .prompt(session: "s2", text: "go", mode: .redirect))
        XCTAssertEqual(try action(#"{"kind":"answer","session":"s1","option":2,"label":"B","text":"x"}"#),
                       .answer(session: "s1", option: 2, label: "B", text: "x"))
        XCTAssertEqual(try action(#"{"kind":"allow","session":"s1"}"#), .allow(session: "s1"))
        XCTAssertEqual(try action(#"{"kind":"deny","session":"s1"}"#), .deny(session: "s1"))
        XCTAssertEqual(try action(#"{"kind":"approvePlan","session":"s3","feedback":"ok"}"#),
                       .approvePlan(session: "s3", feedback: "ok"))
        XCTAssertEqual(try action(#"{"kind":"sendBackPlan","session":"s3","feedback":"no"}"#),
                       .sendBackPlan(session: "s3", feedback: "no"))
        XCTAssertEqual(try action(#"{"kind":"interrupt","session":"s1"}"#), .interrupt(session: "s1"))
        XCTAssertEqual(try action(#"{"kind":"select","session":"s1"}"#), .select(session: "s1"))
        XCTAssertEqual(try action(#"{"kind":"close","session":"s1"}"#), .close(session: "s1"))
        XCTAssertEqual(try action(#"{"kind":"open","project":"p","agent":"claude","name":"n","prompt":"hi"}"#),
                       .open(project: "p", agent: "claude", name: "n", prompt: "hi"))
        XCTAssertEqual(try action(#"{"kind":"investigate","sessions":["s1","s2"],"question":"why"}"#),
                       .investigate(sessions: ["s1", "s2"], question: "why"))
        XCTAssertEqual(try action(#"{"kind":"repeatLast"}"#), .repeatLast)
    }

    func testUnknownKindIsMalformed() {
        XCTAssertThrowsError(try plan(#"{"actions":[{"kind":"launchMissiles"}]}"#)) {
            guard case TowerPlanError.malformed = $0 else { return XCTFail("\($0)") }
        }
    }

    func testPromptWithoutModeDefaultsToNow() throws {
        XCTAssertEqual(try action(#"{"kind":"prompt","session":"s1","text":"go"}"#),
                       .prompt(session: "s1", text: "go", mode: .now))
    }

    func testQuestionWithActionsKeepsBoth() throws {
        let p = try plan(#"{"actions":[{"kind":"allow","session":"s1"}],"question":"which one?","say":"ok"}"#)
        XCTAssertEqual(p.actions, [.allow(session: "s1")])
        XCTAssertEqual(p.question, "which one?")
        XCTAssertEqual(p.say, "ok")
    }

    func testMissingActionsKeyMeansNone() throws {
        let p = try plan(#"{"say":"hello"}"#)
        XCTAssertEqual(p.actions, [])
    }

    func testEmptyReplyIsMalformed() {
        XCTAssertThrowsError(try plan(#"{}"#))
        XCTAssertThrowsError(try plan(#"{"actions":[]}"#))
        XCTAssertThrowsError(try plan("not json"))
    }

    func testSchemaNamesEveryKind() {
        for kind in ["prompt", "answer", "allow", "deny", "approvePlan", "sendBackPlan", "interrupt",
                     "select", "close", "open", "investigate", "repeatLast"] {
            XCTAssertTrue(TowerPlan.jsonSchema.contains("\"\(kind)\""), kind)
        }
        XCTAssertNotNil(try? JSONSerialization.jsonObject(with: Data(TowerPlan.jsonSchema.utf8)))
    }

    func testRequestAndReplyRoundTrip() throws {
        let s = UUID()
        let req = TowerRequest(text: "hi", token: UUID(), selected: s,
                               lastRead: TowerReadRef(session: s, callID: "c1"), confirm: UUID())
        XCTAssertEqual(try JSONDecoder().decode(TowerRequest.self, from: JSONEncoder().encode(req)), req)
        let reply = TowerReply(say: "done", done: [TowerDone(session: s, line: "sent")],
                               pending: TowerPending(id: UUID(), session: s, line: "close it?"),
                               asking: true, errorCode: "busy")
        XCTAssertEqual(try JSONDecoder().decode(TowerReply.self, from: JSONEncoder().encode(reply)), reply)
    }

    func testContextEncodes() throws {
        let c = TowerContext(sessions: [.init(handle: "s1", name: "n", project: "p", agent: "claude",
                                              status: "busy", open: nil, selected: true)],
                             recent: ["you: hi"], lastRead: "s1 reply", projects: ["p"])
        let o = try JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Any]
        XCTAssertEqual((o?["sessions"] as? [Any])?.count, 1)
    }
}
