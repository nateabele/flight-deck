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

    func testReviewEditRoundTripsEachActionWithOnlyWhatItCarries() throws {
        try roundTrip(.intakeReviewEdit(id: intake, token: token, action: "set", task: "new:n1",
                                        fields: ["title": "Renamed", "estimate": ""], other: nil),
                      op: "intake.reviewEdit", keys: ["op", "id", "token", "action", "task", "fields"])
        try roundTrip(.intakeReviewEdit(id: intake, token: token, action: "link", task: "new:n2", fields: nil, other: "fd-9"),
                      op: "intake.reviewEdit", keys: ["op", "id", "token", "action", "task", "other"])
        for action in ["undo", "redo"] {
            try roundTrip(.intakeReviewEdit(id: intake, token: token, action: action, task: nil, fields: nil, other: nil),
                          op: "intake.reviewEdit", keys: ["op", "id", "token", "action"])
        }
        // An action this build does not know decodes: the Mac refuses it in a code, not by ending the socket.
        try roundTrip(.intakeReviewEdit(id: intake, token: token, action: "somethingNewer", task: nil, fields: nil, other: nil),
                      op: "intake.reviewEdit", keys: ["op", "id", "token", "action"])
    }

    func testReviewEditDecodesFromTheBytesTheCLISends() throws {
        let json = #"{"op":"intake.reviewEdit","id":"\#(intake.uuidString)","token":"\#(token.uuidString)","action":"unlink","task":"a","other":"b"}"#
        XCTAssertEqual(try JSONDecoder().decode(FleetCommand.self, from: Data(json.utf8)),
                       .intakeReviewEdit(id: intake, token: token, action: "unlink", task: "a", fields: nil, other: "b"))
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

    func testBlockerReplyRoundTripsItsAnswersByFieldAndItsNote() throws {
        let command = FleetCommand.intakeBlockerReply(
            id: intake, token: token, task: "new:t1", blockerKey: "k1",
            answers: ["retention": ["7 years"], "stores": ["S3", "SQLite"], "keySet": ["true"], "region": ["eu-west-1"]],
            note: "Use the EU bucket.\nThanks")
        try roundTrip(command, op: "intake.blockerReply", keys: ["op", "id", "token", "task", "blockerKey", "answers", "text"])
        // Nothing answered and no note decodes cleanly: the Mac refuses it in words.
        try roundTrip(.intakeBlockerReply(id: intake, token: token, task: "fd-9", blockerKey: "k", answers: [:], note: ""),
                      op: "intake.blockerReply", keys: ["op", "id", "token", "task", "blockerKey", "answers", "text"])
    }

    /// A released task's live fields and its agent's block are additive: a review from a Mac that
    /// predates them decodes with them nil, and a newer one round-trips them.
    func testLiveTaskFieldsAreOptionalSoAnOlderMacStaysReadable() throws {
        let older = Data(#"""
        {"state":"released","summary":"1 new task","canRelease":false,"releaseButton":"Release 1 New Task",
         "confirmation":"","visualWarnings":[],"canSendBack":false,
         "tasks":[{"op":0,"id":"new:t1","title":"First","origin":"new","labels":[],"isDropped":false,
                   "alsoDrops":0,"revised":false,"reviewEdited":false,"waitsForRelease":false,
                   "dependsOn":[],"neededBy":[],"status":"inProgress"}]}
        """#.utf8)
        let decoded = try JSONDecoder().decode(WireReleaseReview.self, from: older)
        XCTAssertNil(decoded.progress)
        XCTAssertNil(decoded.tasks.first?.holder)
        XCTAssertNil(decoded.tasks.first?.blocker)

        var newer = Self.review
        newer.state = "released"
        newer.progress = "Released: 1 in progress · 2 done"
        newer.tasks[0].holder = "PinkPelican"
        newer.tasks[0].blocker = WireTaskBlocker(
            key: "abc", agentName: "PinkPelican", summary: "Need the audit retention period",
            since: Date(timeIntervalSince1970: 1_800_000_000),
            fields: [WireBlockerField(id: "retention", label: "Audit log retention", kind: "choice", options: ["1 year", "7 years"]),
                     WireBlockerField(id: "notes", label: "Anything about S3", kind: "longText")])
        newer.tasks[1].blocker = WireTaskBlocker(key: "def", agentName: "BlueOtter", summary: "Which region?")
        XCTAssertEqual(try JSONDecoder().decode(WireReleaseReview.self, from: JSONEncoder().encode(newer)), newer)
        XCTAssertNil(try object(newer.tasks[2])["blocker"], "no block, no key")
    }

    func testTheBlockerReplyFlagIsOptionalSoAnOlderMacStaysReadable() throws {
        var detail = WireIntakeDetail(
            etag: "e", project: UUID(),
            summary: WireIntakeSummary(id: UUID(), title: "T", state: "released", needsAttention: false, createdAt: Date(timeIntervalSince1970: 0)),
            intent: "i", servedAt: Date(timeIntervalSince1970: 0))
        XCTAssertNil(try object(detail)["blockerReply"])
        XCTAssertNil(try JSONDecoder().decode(WireIntakeDetail.self, from: JSONEncoder().encode(detail)).blockerReply)
        detail.blockerReply = true
        XCTAssertEqual(try JSONDecoder().decode(WireIntakeDetail.self, from: JSONEncoder().encode(detail)).blockerReply, true)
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

    /// The ETA fields are additive: a review from a Mac that predates them decodes with them nil, and
    /// a newer one round-trips them (dates as the blocker's `since` travels).
    func testEtaFieldsAreOptionalSoAnOlderMacStaysReadable() throws {
        let older = Data(#"""
        {"state":"released","summary":"1 new task","canRelease":false,"releaseButton":"Release 1 New Task",
         "confirmation":"","visualWarnings":[],"canSendBack":false,
         "tasks":[{"op":0,"id":"new:t1","title":"First","origin":"new","labels":[],"isDropped":false,
                   "alsoDrops":0,"revised":false,"reviewEdited":false,"waitsForRelease":false,
                   "dependsOn":[],"neededBy":[]}]}
        """#.utf8)
        let decoded = try JSONDecoder().decode(WireReleaseReview.self, from: older)
        XCTAssertNil(decoded.projectETA)
        XCTAssertNil(decoded.waveSpans)
        let task = try XCTUnwrap(decoded.tasks.first)
        XCTAssertNil(task.estimateMinutes)
        XCTAssertNil(task.estimateIsFallback)
        XCTAssertNil(task.elapsedMinutes)
        XCTAssertNil(task.actualMinutes)
        XCTAssertNil(task.overrun)

        var newer = Self.review
        newer.state = "released"
        newer.tasks[0].estimateMinutes = 25
        newer.tasks[0].elapsedMinutes = 18
        newer.tasks[0].overrun = false
        newer.tasks[1].estimateIsFallback = true
        newer.tasks[2].actualMinutes = 32
        newer.waveSpans = [WireWaveSpan(wave: 0, minutes: 25), WireWaveSpan(wave: 1, minutes: 40)]
        newer.projectETA = WireProjectETA(
            minutes: 65, floorMinutes: 50, cap: 3, unestimated: 1, waitingOutside: 0,
            etaAt: Date(timeIntervalSince1970: 1_800_003_900), paused: false, currentWave: 2, waveCount: 3,
            reestimatedAfterWave: 1, reestimating: true)
        XCTAssertEqual(try JSONDecoder().decode(WireReleaseReview.self, from: JSONEncoder().encode(newer)), newer)
        XCTAssertNil(try object(newer.tasks[2])["estimateMinutes"], "no estimate, no key")

        let review = WireProjectETA(minutes: 30, floorMinutes: 30, cap: 3, unestimated: 0, waitingOutside: 0)
        let json = try object(review)
        XCTAssertEqual(Set(json.keys), ["minutes", "floorMinutes", "cap", "unestimated", "waitingOutside"],
                       "a review's ETA carries none of the released tail")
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
