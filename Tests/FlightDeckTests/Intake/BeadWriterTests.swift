import XCTest
import IntakeKit
@testable import FlightDeck

/// Records argv and answers canned replies keyed by `"<exe> <args[0]>"` (e.g. `"br create"`),
/// mirroring `MultiRunner` (Observe) — unknown keys return `("", 127)`, "command not found",
/// so a step this test never expects to reach shows up as a loud failure rather than a
/// silent success.
final class RecordingRunner: FlywheelProcessRunner, @unchecked Sendable {
    private(set) var calls: [[String]] = []
    let replies: [String: (String, Int32)]
    init(replies: [String: (String, Int32)]) { self.replies = replies }
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        calls.append([exe] + args)
        let key = ([exe] + args.prefix(1)).joined(separator: " ")
        return replies[key] ?? ("", 127)
    }
}

@MainActor
final class BeadWriterTests: XCTestCase {
    func testCreateThenDependResolvesTempIds() async {
        let r = RecordingRunner(replies: [
            "br create": (#"{"id":"b9"}"#, 0), "br dep": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "flightdeck-intake:X")
        let out = await w.apply([.create(NewBead(tempId: "n1", title: "T", description: "d")),
                                 .depend(dependent: .new("n1"), dependency: .existing("b1"), kind: .blocks)], project: "/p")
        XCTAssertNil(out.error); XCTAssertEqual(out.applied, 2); XCTAssertEqual(out.idMap, ["n1": "b9"])
        XCTAssertEqual(r.calls[1], ["br", "dep", "add", "b9", "b1", "--type", "blocks", "--actor", "flightdeck-intake:X"])
    }
    private let stampID = UUID(uuidString: "6F1C2B9A-0000-4000-8000-000000000001")!

    func testCreateCarriesTheIntakeStamp() async {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a", stampIntake: stampID)
        _ = await w.apply([.create(NewBead(tempId: "n1", title: "T", description: "d"))], project: "/p")
        let args = r.calls[0]
        let flag = args.firstIndex(of: "--external-ref")
        XCTAssertNotNil(flag)
        XCTAssertEqual(flag.map { args[$0 + 1] }, "fd:\(stampID.uuidString):n1")
    }
    func testNoStampWithoutAnIntake() async {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        _ = await w.apply([.create(NewBead(tempId: "n1", title: "T", description: "d"))], project: "/p")
        XCTAssertFalse(r.calls[0].contains("--external-ref"))
    }
    func testADuplicateStampReusesTheExistingTask() async {
        let ref = "fd:\(stampID.uuidString):n1"
        let reply = "{\n  \"error\": {\n    \"code\": \"CONFIG_ERROR\",\n    \"message\": \"Configuration error: External reference '\(ref)' already exists on issue fd-abc\"\n  }\n}"
        let r = RecordingRunner(replies: ["br create": (reply, 7), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a", stampIntake: stampID)
        let out = await w.apply([.create(NewBead(tempId: "n1", title: "T", description: "d"))], project: "/p")
        XCTAssertNil(out.error)
        XCTAssertEqual(out.idMap, ["n1": "fd-abc"])
    }
    func testAnotherCreateFailureStillFails() async {
        let r = RecordingRunner(replies: ["br create": (#"{"error":{"message":"database is locked"}}"#, 7)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a", stampIntake: stampID)
        let out = await w.apply([.create(NewBead(tempId: "n1", title: "T", description: "d"))], project: "/p")
        XCTAssertNotNil(out.error)
        XCTAssertTrue(out.idMap.isEmpty)
    }
    func testACreateWithAnEstimatePassesDashE() async {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let out = await w.apply([.create(NewBead(tempId: "n1", title: "T", description: "d", estimateMinutes: 25))], project: "/p")
        XCTAssertNil(out.error)
        let args = r.calls[0]
        let flag = args.firstIndex(of: "-e")
        XCTAssertNotNil(flag)
        XCTAssertEqual(flag.map { args[$0 + 1] }, "25")
    }
    func testACreateWithoutAnEstimateOmitsDashE() async {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        _ = await w.apply([.create(NewBead(tempId: "n1", title: "T", description: "d"))], project: "/p")
        XCTAssertFalse(r.calls[0].contains("-e"))
    }
    func testAnUpdateWithAnEstimatePassesEstimate() async {
        let r = RecordingRunner(replies: ["br update": ("", 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let out = await w.apply([.update(id: "b1", set: FieldSet(title: "x", estimateMinutes: 40))], project: "/p")
        XCTAssertNil(out.error)
        let args = r.calls[0]
        let flag = args.firstIndex(of: "--estimate")
        XCTAssertNotNil(flag)
        XCTAssertEqual(flag.map { args[$0 + 1] }, "40")
    }
    func testAnEstimateOnlyUpdateIsNotABareActorUpdate() async {
        let r = RecordingRunner(replies: ["br update": ("", 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let out = await w.apply([.update(id: "b1", set: FieldSet(estimateMinutes: 40))], project: "/p")
        XCTAssertNil(out.error)
        XCTAssertEqual(r.calls[0], ["br", "update", "b1", "--estimate", "40", "--actor", "a"])
    }
    func testFailureMidwayRecordsPartial() async {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br dep": ("database is locked", 1)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let out = await w.apply([.create(NewBead(tempId: "n1", title: "T", description: "d")),
                                 .depend(dependent: .new("n1"), dependency: .existing("b1"), kind: .blocks),
                                 .update(id: "b1", set: FieldSet(title: "x"))], project: "/p")
        XCTAssertEqual(out.applied, 1)
        XCTAssertTrue(out.error?.contains("dep") == true)
        XCTAssertEqual(r.calls.count, 2)                // stopped; never reached update
    }
    func testRecheckMismatchStops() async {
        let r = RecordingRunner(replies: ["br show": (#"[{"id":"b1","title":"t","status":"in_progress","assignee":"X"}]"#, 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let out = await w.apply([.recheck(id: "b1", pre: Precondition(status: "open", assignee: nil)),
                                 .update(id: "b1", set: FieldSet(title: "x"))], project: "/p")
        XCTAssertEqual(out.applied, 0); XCTAssertNotNil(out.error)
    }
    func testEmptyPlanSyncsAndReturnsCleanOutcome() async {
        let r = RecordingRunner(replies: ["br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let out = await w.apply([], project: "/p")
        XCTAssertNil(out.error); XCTAssertEqual(out.applied, 0)
        XCTAssertEqual(r.calls.last, ["br", "sync", "--flush-only", "--actor", "a"])
    }
    func testSuccessfulApplyFlushesSync() async {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let out = await w.apply([.create(NewBead(tempId: "n1", title: "T", description: "d"))], project: "/p")
        XCTAssertNil(out.error)
        XCTAssertEqual(r.calls.last, ["br", "sync", "--flush-only", "--actor", "a"])
    }
    func testReopenPostsCommentThenReopens() async {
        let r = RecordingRunner(replies: ["br reopen": ("", 0), "br comments": ("", 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "flightdeck-intake:X")
        let out = await w.apply([.reopen(id: "b1", reason: "needs more work")], project: "/p")
        XCTAssertNil(out.error); XCTAssertEqual(out.applied, 1)
        XCTAssertEqual(r.calls[0], ["br", "reopen", "b1", "--actor", "flightdeck-intake:X"])
        XCTAssertEqual(r.calls[1], ["br", "comments", "add", "b1",
                                     "Reopened by Flight Deck intake: needs more work", "--actor", "flightdeck-intake:X"])
    }
    func testNeedCreateArgs() async throws {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let need = Need(kind: .credential, source: .declared)
        let bead = NewBead(tempId: "n1", title: "Need", description: "prose", labels: ["need", "extra"], need: need)
        let out = await w.apply([.create(bead)], project: "/p")
        XCTAssertNil(out.error)
        let args = r.calls[0]
        let status = try XCTUnwrap(args.firstIndex(of: "--status"))
        XCTAssertEqual(args[status + 1], "deferred")
        let labels = try XCTUnwrap(args.firstIndex(of: "-l"))
        XCTAssertEqual(args[labels + 1], "need,extra,need:credential")
        let description = try XCTUnwrap(args.firstIndex(of: "--description"))
        XCTAssertTrue(args[description + 1].hasPrefix("prose"))
        XCTAssertTrue(args[description + 1].trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("```"))
        XCTAssertTrue(args[description + 1].contains("```fd-need"))
        XCTAssertFalse(args.contains("--agent-context"))
    }
    func testCloseStep() async {
        let r = RecordingRunner(replies: ["br close": ("", 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let out = await w.apply([.close(id: .existing("b9"), reason: "probe passed: FOO set")], project: "/p")
        XCTAssertNil(out.error); XCTAssertEqual(out.applied, 1)
        XCTAssertEqual(r.calls[0], ["br", "close", "b9", "--reason", "probe passed: FOO set", "--actor", "a"])
    }
    /// `FlywheelProcessRunner` discards stderr, so a failure with empty stdout (a real
    /// possibility — `br` sometimes writes only to stderr) must still name what happened.
    /// Without the exit code in the message, this case degrades to `"reopen b1: "` — the
    /// step description with no information about the failure at all.
    func testFailureWithEmptyStdoutStillReportsTheExitCode() async {
        let r = RecordingRunner(replies: ["br reopen": ("", 1)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let out = await w.apply([.reopen(id: "b1", reason: "r")], project: "/p")
        XCTAssertEqual(out.applied, 0)
        XCTAssertTrue(out.error?.contains("reopen b1") == true, out.error ?? "nil")
        XCTAssertTrue(out.error?.contains("exit 1") == true, out.error ?? "nil")
    }
    /// End to end over the real planner: "reopen c1, and c1 is blocked by a new bead". The
    /// reopen flips c1 to open before the held edge's recheck reads it, so that recheck must
    /// not demand the triage-time `closed` — FD's own write would fail FD's own check and every
    /// such release would stop `.partiallyReleased` one step short.
    func testReopenPlusHeldEdgeOnTheSameBeadAppliesInFull() async throws {
        let closed = Precondition(status: "closed", assignee: nil)
        let cs = ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops: [
            .createBead(NewBead(tempId: "n1", title: "n", description: "d")),
            .reopen(id: "c1", reason: "r", pre: closed),
            .addEdge(from: .existing("c1"), to: .new("n1"), kind: .blocks)])
        let g = GraphSnapshot(beads: ["c1": BeadSnapshot(id: "c1", title: "c", status: "closed")])
        let steps = ApplyPlanner.plan(try ChangeSetValidator.validate(cs, against: g).get(), skipping: [])
        let r = ReopeningRunner()
        let out = await BeadWriter(runner: r, brPath: "br", actor: "a").apply(steps, project: "/p")
        XCTAssertNil(out.error, out.error ?? "")
        XCTAssertEqual(out.applied, steps.count)
        XCTAssertTrue(r.calls.contains(["br", "dep", "add", "c1", "b9", "--type", "blocks", "--actor", "a"]), "\(r.calls)")
    }
}

/// A `br` whose `show c1` answers closed until `reopen c1` has run, then open — the one
/// piece of state the reopen+held-edge release depends on, which `RecordingRunner`'s fixed
/// replies cannot model.
private final class ReopeningRunner: FlywheelProcessRunner, @unchecked Sendable {
    private(set) var calls: [[String]] = []
    private var reopened = false
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        calls.append([exe] + args)
        switch args.first {
        case "show":
            return (#"[{"id":"c1","title":"c","status":"\#(reopened ? "open" : "closed")"}]"#, 0)
        case "reopen":
            reopened = true
            return ("", 0)
        case "create": return (#"{"id":"b9"}"#, 0)
        default: return ("", 0)
        }
    }
}

/// What a failed step says, and how a resumed release avoids making a task twice (2026-12-22:
/// the release error was a task's whole description, then `: exit 4: {`).
@MainActor
final class BeadWriterReleaseErrorTests: XCTestCase {
    /// br's reply to a label with a `/`, exactly as `br create --json` printed it on 2026-12-22.
    static let labelRefusal = """
    {
      "error": {
        "code": "VALIDATION_FAILED",
        "message": "Validation failed: label: invalid characters (only alphanumeric, hyphen, underscore, colon allowed)",
        "hint": null,
        "retryable": true,
        "context": {
          "field": "label",
          "reason": "invalid characters (only alphanumeric, hyphen, underscore, colon allowed)"
        }
      }
    }
    """

    func testAFailedCreateNamesTheStepAndBrsReasonNotTheDescription() async {
        let r = RecordingRunner(replies: ["br create": (Self.labelRefusal, 4)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let body = String(repeating: "A long task description. ", count: 40)
        let out = await w.apply([.create(NewBead(tempId: "t2", title: "T", description: body, labels: ["mlt/editor"]))], project: "/p")
        XCTAssertEqual(out.error, "create t2: exit 4: Validation failed: label: invalid characters (only alphanumeric, hyphen, underscore, colon allowed)")
        XCTAssertEqual(out.applied, 0)
    }

    func testAReasonOnlyOnStderrIsReported() {
        XCTAssertEqual(BeadWriter.failureReason(stdout: "", stderr: "Error: Nothing to do: all 1 issue(s) skipped\nHint: x"),
                       "Nothing to do: all 1 issue(s) skipped")
        XCTAssertEqual(BeadWriter.failureReason(stdout: "plain words\nmore", stderr: ""), "plain words")
        XCTAssertEqual(BeadWriter.failureReason(stdout: Self.labelRefusal, stderr: "ignored"),
                       "Validation failed: label: invalid characters (only alphanumeric, hyphen, underscore, colon allowed)")
    }

    /// A markdown list is the commonest description there is; br reads a separate `- item` as a flag.
    func testValuesStartingWithADashAreAttachedToTheirFlag() async {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br update": ("", 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let out = await w.apply([.create(NewBead(tempId: "n1", title: "-T", description: "- item", acceptance: "- [ ] done")),
                                 .update(id: "b1", set: FieldSet(description: "- changed"))], project: "/p")
        XCTAssertNil(out.error)
        XCTAssertTrue(r.calls[0].contains("--title=-T"), "\(r.calls[0])")
        XCTAssertTrue(r.calls[0].contains("--description=- item"))
        XCTAssertTrue(r.calls[0].contains("--acceptance=- [ ] done"))
        XCTAssertTrue(r.calls[1].contains("--description=- changed"), "\(r.calls[1])")
        // Everything else keeps its usual shape.
        XCTAssertEqual(r.calls[0][r.calls[0].firstIndex(of: "-t")! + 1], "task")
    }

    func testAResumedReleaseReusesTheTasksItAlreadyMade() async {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b10"}"#, 0), "br dep": ("", 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, brPath: "br", actor: "a")
        let out = await w.apply([.create(NewBead(tempId: "t1", title: "made", description: "d")),
                                 .create(NewBead(tempId: "t2", title: "left", description: "d")),
                                 .depend(dependent: .new("t2"), dependency: .new("t1"), kind: .blocks)],
                                project: "/p", created: ["t1": "tessera-ab29"])
        XCTAssertNil(out.error)
        XCTAssertEqual(out.applied, 3)
        XCTAssertEqual(out.idMap, ["t1": "tessera-ab29", "t2": "b10"])
        XCTAssertEqual(r.calls.filter { $0[1] == "create" }.count, 1, "\(r.calls)")
        XCTAssertEqual(Array(r.calls[1].prefix(5)), ["br", "dep", "add", "b10", "tessera-ab29"])
    }

    /// A met need's close step runs again on resume; br answers exit 3, "already closed".
    func testClosingAnAlreadyClosedTaskIsDone() async {
        let r = StderrRunner(stderr: "Error: Nothing to do: all 1 issue(s) skipped — b1: already closed", exit: 3)
        let out = await BeadWriter(runner: r, brPath: "br", actor: "a").apply([.close(id: .existing("b1"), reason: "met")], project: "/p")
        XCTAssertNil(out.error)
        XCTAssertEqual(out.applied, 1)
    }
}

/// Answers every call with `stderr` and `exit`, except `sync`.
private final class StderrRunner: FlywheelProcessRunner, @unchecked Sendable {
    let stderr: String, exit: Int32
    init(stderr: String, exit: Int32) { self.stderr = stderr; self.exit = exit }
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        let r = try await runCapturingStderr(exe, args, cwd: cwd); return (r.stdout, r.exitCode)
    }
    func runCapturingStderr(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        args.first == "sync" ? ("", "", 0) : ("", stderr, exit)
    }
}
