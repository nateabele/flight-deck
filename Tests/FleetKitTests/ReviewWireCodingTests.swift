import XCTest
@testable import FleetKit

/// The phone's Review and Release wire (`intake.review`, `intake.reviewOp`, `intake.release`,
/// `intake.sendBack`): the bytes, since an op this build cannot decode ends the socket.
final class ReviewWireCodingTests: XCTestCase {
    private let intake = UUID(), token = UUID()

    private func object<T: Encodable>(_ value: T) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    private func roundTrip(_ command: FleetCommand, op: String, keys: Set<String>,
                           file: StaticString = #filePath, line: UInt = #line) throws {
        let data = try JSONEncoder().encode(command)
        XCTAssertEqual(try JSONDecoder().decode(FleetCommand.self, from: data), command, file: file, line: line)
        let json = try object(command)
        XCTAssertEqual(json["op"] as? String, op, file: file, line: line)
        XCTAssertEqual(Set(json.keys), keys, file: file, line: line)
    }

    func testReviewOpRoundTripsEachActionUnjudged() throws {
        for action in ["drop", "restore", "confirm", "somethingNewer"] {
            try roundTrip(.intakeReviewOp(id: intake, token: token, op: 7, action: action), op: "intake.reviewOp",
                          keys: ["op", "id", "token", "index", "action"])
        }
    }

    func testReleaseRoundTrips() throws {
        try roundTrip(.intakeRelease(id: intake, token: token), op: "intake.release", keys: ["op", "id", "token"])
    }

    func testSendBackRoundTripsItsNoteAndNodeIDs() throws {
        let command = FleetCommand.intakeSendBack(id: intake, token: token, note: "Split the first\nin two",
                                                  chosen: ["new:t1", "fd-abc"])
        try roundTrip(command, op: "intake.sendBack", keys: ["op", "id", "token", "text", "chosen"])
        // An empty note decodes cleanly: the Mac refuses it in words rather than ending the socket.
        try roundTrip(.intakeSendBack(id: intake, token: token, note: "", chosen: []), op: "intake.sendBack",
                      keys: ["op", "id", "token", "text", "chosen"])
    }

    /// A read, so a request answered on its `cid`, like `intake.plan`.
    func testReviewIsARequestAnsweredWithAReview() throws {
        let request = FleetRequest.intakeReview(id: intake)
        let data = try JSONEncoder().encode(request)
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: data), request)
        let json = try object(request)
        XCTAssertEqual(json["op"] as? String, "intake.review")
        XCTAssertEqual(json["intake"] as? String, intake.uuidString)

        let frame = ServerFrame.intakeReview(cid: 12, Self.review)
        let reply = try JSONEncoder().encode(frame)
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: reply), frame)
        XCTAssertEqual(frame.correlationID, 12)
        XCTAssertNil(try object(frame)["seq"])
        XCTAssertEqual(try object(frame)["t"] as? String, "intakeReview")
    }

    func testTheDetailFlagAndTagAreOptionalSoAnOlderMacStaysReadable() throws {
        var detail = WireIntakeDetail(
            etag: "e", project: UUID(),
            summary: WireIntakeSummary(id: UUID(), title: "T", state: "review", needsAttention: true, createdAt: Date(timeIntervalSince1970: 0)),
            intent: "i", servedAt: Date(timeIntervalSince1970: 0))
        var json = try object(detail)
        XCTAssertNil(json["review"], "absent from a Mac that predates it")
        XCTAssertNil(json["reviewTag"])
        detail.review = true
        detail.reviewTag = "abc"
        json = try object(detail)
        XCTAssertEqual(json["review"] as? Bool, true)
        let again = try JSONDecoder().decode(WireIntakeDetail.self, from: JSONEncoder().encode(detail))
        XCTAssertEqual(again.reviewTag, "abc")
    }

    /// The wave map's fields are additive: a review from a Mac that predates them decodes with
    /// them nil (the phone then shows the list only), and a newer one round-trips them.
    func testTheWaveMapFieldsAreOptionalSoAnOlderMacStaysReadable() throws {
        let older = Data(#"""
        {"state":"review","summary":"1 new task","canRelease":true,"releaseButton":"Release 1 New Task",
         "confirmation":"Writes 1 new task.","visualWarnings":[],"canSendBack":false,
         "tasks":[{"op":0,"id":"new:t1","title":"First","origin":"new","labels":[],"isDropped":false,
                   "alsoDrops":0,"revised":false,"reviewEdited":false,"waitsForRelease":false,
                   "dependsOn":[],"neededBy":[]}]}
        """#.utf8)
        let decoded = try JSONDecoder().decode(WireReleaseReview.self, from: older)
        XCTAssertNil(decoded.contextTasks)
        let task = try XCTUnwrap(decoded.tasks.first)
        XCTAssertNil(task.wave)
        XCTAssertNil(task.dependsOnIDs)
        XCTAssertNil(task.neededByIDs)
        XCTAssertNil(task.status)

        var newer = Self.review
        newer.tasks[0].wave = 0
        newer.tasks[0].dependsOnIDs = []
        newer.tasks[0].neededByIDs = ["new:t2"]
        newer.tasks[0].status = "ready"
        newer.contextTasks = [WireContextTask(id: "fd-12", title: "Settings window", shownID: "fd-12", wave: 0,
                                              status: "inProgress", neededByIDs: ["new:t2"])]
        XCTAssertEqual(try JSONDecoder().decode(WireReleaseReview.self, from: JSONEncoder().encode(newer)), newer)
    }

    static let review = WireReleaseReview(
        state: "review", summary: "3 new tasks · 1 edit", droppedLine: "1 dropped", canRelease: false,
        releaseHelp: "Release is blocked: 1 task changed since triage. Confirm or drop it first.",
        releaseButton: "Release 3 New Tasks", confirmation: "Writes 3 new tasks · 1 edit.",
        exportRefusal: "docs/plans/x has uncommitted changes.", visualWarnings: ["A chart was removed."],
        canSendBack: true,
        tasks: [
            WireReviewTask(op: 0, id: "new:t1", title: "First", origin: "new", type: "task", priority: 2,
                           labels: ["ios"], description: "d", acceptance: "a", alsoDrops: 2,
                           revised: true, reviewEdited: true, dependsOn: [], neededBy: ["Second"]),
            WireReviewTask(op: 5, id: "fd-1", title: "Old", origin: "edit",
                           drift: WireTaskDrift(kind: "drifted", reason: "fd-1 was open at triage and is in_progress now"),
                           waitsForRelease: true, shownID: "fd-1"),
            WireReviewTask(op: 3, id: "new:t3", title: "Gone", origin: "new", isDropped: true, undoOp: 3),
        ],
        result: WireReleaseResult(taskCount: 3, error: nil, warnings: ["No session for alice."]))
}
