import XCTest
@testable import FleetKit

final class TowerWireTests: XCTestCase {
    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    private let request = TowerRequest(text: "tell Billing to run the tests", token: UUID(), selected: UUID(),
                                       lastRead: TowerReadRef(session: UUID(), callID: "toolu_1"), confirm: UUID())

    func testTheRequestAndReplySurviveTheWire() throws {
        let frame = ClientFrame.req(cid: 7, .tower(request))
        XCTAssertEqual(try roundTrip(frame), frame)
        let bare = ClientFrame.req(cid: 8, .tower(TowerRequest(text: "hi", token: UUID())))
        XCTAssertEqual(try roundTrip(bare), bare)

        let reply = ServerFrame.towerReply(cid: 7, TowerReply(
            say: "Told Billing. Allow Auth to push to master?",
            done: [TowerDone(session: UUID(), line: "Told Billing.")],
            pending: TowerPending(id: UUID(), session: UUID(), line: "Allow Auth to push to master?"),
            asking: false, errorCode: nil))
        XCTAssertEqual(try roundTrip(reply), reply)
    }

    func testTheOpIsTowerRequest() throws {
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(FleetRequest.tower(request))) as? [String: Any]
        XCTAssertEqual(json?["op"] as? String, "tower.request")
        XCTAssertTrue(FleetRequest.opNames.contains("tower.request"))
    }

    /// An installed phone from before the tower cannot decode `towerReply`. It is safe because
    /// the Mac sends one only on the `cid` of a request that asked, which such a phone never sends:
    /// the frame is a correlated, single reply, never a sequenced event or an open stream.
    func testAnOlderClientNeverReceivesATowerReplyUnasked() throws {
        let reply = ServerFrame.towerReply(cid: 42, TowerReply(say: "Told Billing."))
        XCTAssertEqual(reply.correlationID, 42)
        XCTAssertFalse(reply.continuesStream)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any]
        XCTAssertNil(json?["seq"], "a sequenced frame would be broadcast to every attached client")
        XCTAssertEqual(json?["cid"] as? Int, 42)
    }

    /// The CLI's `--yes` has no pending id to send: it runs again as a new process. The zero id
    /// means "the latest pending", and must never collide with a real one.
    func testTheLatestPendingSentinelIsTheZeroID() {
        XCTAssertEqual(TowerRequest.latestPending.uuidString, "00000000-0000-0000-0000-000000000000")
    }

    // MARK: instructions

    /// A live Haiku run chose `wait` for a plain "run the tests"; the instructions must make a
    /// plain request `now` and keep the other two for the words that ask for them.
    func testTheInstructionsDefineEachPromptMode() {
        let s = TowerInstructions.system
        for needle in ["\"now\"", "\"redirect\"", "\"wait\"", "plain", "stop", "until"] {
            XCTAssertTrue(s.contains(needle), needle)
        }
        for kind in ["prompt", "answer", "allow", "deny", "approvePlan", "sendBackPlan", "interrupt", "select",
                     "close", "open", "investigate", "repeatLast"] {
            XCTAssertTrue(s.contains("`\(kind)`"), kind)
        }
    }

    func testTheUserMessageIsTheContextAsJSONThenTheWords() throws {
        let context = TowerContext(sessions: [.init(handle: "s1", name: "Billing", project: "pay", agent: "claude",
                                                    status: "idle", open: nil, selected: true)],
                                   recent: ["you: hi", "tower: Hello."], lastRead: nil, projects: ["pay"])
        let message = TowerInstructions.user(context: context, said: "run the tests")
        let data = Data(message.utf8)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(object?["said"] as? String, "run the tests")
        let fleet = object?["fleet"] as? [String: Any]
        let sessions = fleet?["sessions"] as? [[String: Any]]
        XCTAssertEqual(sessions?.first?["handle"] as? String, "s1")
        XCTAssertEqual(sessions?.first?["name"] as? String, "Billing")
    }

    // MARK: context

    func testContextUsesHandlesAndMarksWhatIsOpenAndSelected() {
        let a = UUID(), b = UUID()
        let view = TowerFleetView(sessions: [
            .init(id: a, handle: "s1", name: "Billing", activity: "busy", project: "pay", agent: "claude"),
            .init(id: b, handle: "s2", name: "Auth", activity: "waiting", openCall: "toolu_9", isPermission: true,
                  requestSummary: "push to master", project: "auth", agent: "codex"),
        ], projects: ["pay", "auth", "docs"])
        let c = TowerContext(view: view, selected: b, recent: ["you: x"], lastRead: TowerReadRef(session: b, callID: "toolu_9"))
        XCTAssertEqual(c.sessions.map(\.handle), ["s1", "s2"])
        XCTAssertEqual(c.sessions.map(\.selected), [false, true])
        XCTAssertEqual(c.sessions[1].status, "waiting")
        XCTAssertEqual(c.sessions[1].open, "permission: push to master")
        XCTAssertEqual(c.sessions[1].agent, "codex")
        XCTAssertNil(c.sessions[0].open)
        XCTAssertEqual(c.lastRead, "s2 permission")
        XCTAssertEqual(c.projects, ["pay", "auth", "docs"])
    }
}
