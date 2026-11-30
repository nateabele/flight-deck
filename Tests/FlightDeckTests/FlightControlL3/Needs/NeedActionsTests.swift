import XCTest
import IntakeKit
@testable import FlightDeck

private final class NoHeadless: HeadlessRunner, @unchecked Sendable {
    func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
             cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) { (Data(), "", 1) }
}

/// A `br` that records every call and answers by verb; `exits` overrides a verb's exit code.
private final class BrRecorder: FlywheelProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    var exits: [String: Int32] = [:]
    /// A `comments add` on this id exits 1.
    var failComment: String?
    /// What `br list` prints; no tasks unless a test scripts some.
    var list = #"{"issues":[]}"#
    /// What `br show <id>` prints, by id; a show for any other id prints nothing.
    var shows: [String: String] = [:]
    var calls: [[String]] { lock.withLock { _calls } }
    var writes: [[String]] { calls.filter { $0.first != "list" && $0.first != "show" } }

    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        let (out, _, code) = try await runCapturingStderr(exe, args, cwd: cwd)
        return (out, code)
    }

    func runCapturingStderr(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        lock.withLock { _calls.append(args) }
        if args.first == "list" { return (list, "", 0) }
        if args.first == "show" { return (shows[args.dropFirst().first ?? ""] ?? "", "", 0) }
        let code = Array(args.prefix(3)) == ["comments", "add", failComment ?? "-"] ? 1 : exits[args.first ?? ""] ?? 0
        return ("", code == 0 ? "" : "boom", code)
    }
}

/// A probe command that succeeds or fails on demand, and counts its runs.
private final class ProbeCommands: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var exitCode: Int32
    init(exitCode: Int32) { self.exitCode = exitCode }
    var runs: Int { lock.withLock { count } }

    func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
             processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
        lock.withLock { count += 1 }
        return CommandResult(stdout: Data(), stderr: "", exitCode: exitCode)
    }
}

@MainActor
final class NeedActionsTests: XCTestCase {
    private var root: URL!
    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NeedActionsTests-\(UUID())", isDirectory: true)
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private let work = AgentAccount(agent: .claude, displayName: "Work", home: URL(fileURLWithPath: "/tmp/work"))
    private let team = AgentAccount(agent: .claude, displayName: "Field Team", home: URL(fileURLWithPath: "/tmp/team"))
    private let credential = Need(kind: .credential, source: .declared, probe: .env("API_KEY"))

    /// An intake saved first, then a service that loads it (the service reads its store at init):
    /// released, or in review over need n1 (op 0), need n2 (op 1) and task t1 (op 2, needs n1).
    private func setUp(_ br: BrRecorder, probe: Int32 = 0, state: IntakeState,
                       pools: [CapacityPool]? = nil) throws -> (IntakeService, UUID, ProbeCommands) {
        var i = Intake(projectPath: "/p", intent: "Do things")
        i.state = state
        i.recommended = .fullPlan
        i.changeSet = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 1_800_000_000), ops: [
            .createBead(NewBead(tempId: "n1", title: "Key", description: "d", need: credential)),
            .createBead(NewBead(tempId: "n2", title: "Other", description: "d", need: Need(kind: .approval, source: .declared))),
            .createBead(NewBead(tempId: "t1", title: "Task", description: "d")),
            .addEdge(from: .new("t1"), to: .new("n1"), kind: .blocks),
        ])
        try IntakeStore(root: root).save(i)
        let commands = ProbeCommands(exitCode: probe)
        let svc = IntakeService(store: IntakeStore(root: root), headless: NoHeadless(), processRunner: br,
                                triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                                inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
        svc.needCommandRunner = commands
        let (work, team) = (work, team)
        let pools = pools ?? [.hosted(id: "claude-a", label: "A", agent: .claude, accounts: [work.id, team.id])]
        svc.needProbeSetup = {
            NeedProbeSetup(pools: pools, accounts: [work, team], environment: { _ in ["SHELL": "/bin/fakesh"] })
        }
        return (svc, i.id, commands)
    }

    private func item(_ id: String, need: Need? = nil, opIndex: Int? = nil, blocks: [String] = []) -> NeedItem {
        NeedItem(id: id, opIndex: opIndex, title: "Key", need: need ?? credential, isMet: false, closeReason: nil,
                 blocks: blocks, unclaimedBlocked: blocks.count)
    }

    private func released(_ br: BrRecorder, exit probe: Int32 = 0) throws -> (IntakeService, UUID, ProbeCommands) {
        try setUp(br, probe: probe, state: .released)
    }

    func testMarkMetFailingProbeDoesNotClose() async throws {
        let br = BrRecorder()
        let (svc, id, _) = try released(br, exit: 1)
        let result = await svc.markNeedMet(item("fd-9", blocks: ["fd-1"]), intake: id, note: nil)
        guard case .probeFailed(let outcome) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(outcome.failingAccounts, ["Work", "Field Team"])
        XCTAssertTrue(br.writes.isEmpty, "no br close, no comment: \(br.writes)")
        XCTAssertEqual(svc.lastProbe["fd-9"], outcome, "a failing run is recorded too")
    }

    func testMarkMetCloseFailureLeavesNeedUnmet() async throws {
        let br = BrRecorder()
        br.exits["close"] = 1
        let (svc, id, _) = try released(br)
        let result = await svc.markNeedMet(item("fd-9", blocks: ["fd-1"]), intake: id, note: nil)
        XCTAssertEqual(result, .failed("br close exited 1: boom"))
        XCTAssertEqual(br.writes.map { $0.first }, ["close"], "no comments after a failed close")
    }

    func testMarkMetCommentsDependents() async throws {
        let br = BrRecorder()
        let (svc, id, _) = try released(br)
        let result = await svc.markNeedMet(item("fd-9", blocks: ["fd-1", "fd-2"]), intake: id, note: nil)
        XCTAssertEqual(result, .met)
        let reason = "probe passed: Work, Field Team"
        XCTAssertEqual(br.writes.map { Array($0.prefix(4)) }, [
            ["close", "fd-9", "--reason", reason],
            ["comments", "add", "fd-1", "Need fd-9 met: \(reason)"],
            ["comments", "add", "fd-2", "Need fd-9 met: \(reason)"],
        ])
        XCTAssertNotNil(svc.lastProbe["fd-9"])
    }

    func testPreReleaseMarkMetSetsResolution() async throws {
        let br = BrRecorder()
        let (svc, id, _) = try setUp(br, state: .review)
        let result = await svc.markNeedMet(item("new:n1", opIndex: 0, blocks: ["new:t1"]), intake: id, note: nil)
        XCTAssertEqual(result, .met)
        XCTAssertEqual(svc.amendments(id)?.amended.ops.compactMap { op -> Need? in
            if case .createBead(let b) = op, b.tempId == "n1" { b.need } else { nil }
        }.first?.met?.reason, "probe passed: Work, Field Team")
        XCTAssertTrue(br.writes.isEmpty)
    }

    func testPreReleaseFailingProbeSetsNothing() async throws {
        let br = BrRecorder()
        let (svc, id, _) = try setUp(br, probe: 1, state: .review)
        let result = await svc.markNeedMet(item("new:n1", opIndex: 0), intake: id, note: nil)
        guard case .probeFailed = result else { return XCTFail("\(result)") }
        XCTAssertNil(svc.intake(id)?.reviewPatch)
    }

    func testNoProbeNeedClosesOnClick() async throws {
        let br = BrRecorder()
        let (svc, id, commands) = try released(br, exit: 1)
        let approval = Need(kind: .approval, source: .declared)
        let result = await svc.markNeedMet(item("fd-9", need: approval), intake: id, note: "Sam said yes")
        XCTAssertEqual(result, .met)
        XCTAssertEqual(commands.runs, 0)
        XCTAssertEqual(br.writes.first.map { Array($0.prefix(4)) }, ["close", "fd-9", "--reason", "met: Sam said yes"])
        XCTAssertNil(svc.lastProbe["fd-9"])
    }

    /// T7 (deferred): after release, a dependent's pinned execution block narrows the probe to
    /// its own pool's accounts; the other pool's account never runs it.
    func testPostReleasePinnedBlockNarrowsToItsPool() async throws {
        let br = BrRecorder()
        let block = ExecutionBlock(kind: "code", agent: .claude, model: "m", pool: "claude-a",
                                   source: AssignmentSource(by: .rule, reason: "t", at: Date(timeIntervalSince1970: 0)), pinned: true)
        let context = try ExecutionBlockCodec.encode(block, into: nil)
        let row = try JSONSerialization.data(withJSONObject: ["issues": [["id": "fd-1", "agent_context": context]]])
        br.list = String(decoding: row, as: UTF8.self)
        let pools: [CapacityPool] = [.hosted(id: "claude-a", label: "A", agent: .claude, accounts: [work.id]),
                                     .hosted(id: "claude-b", label: "B", agent: .claude, accounts: [team.id])]
        let (svc, id, commands) = try setUp(br, state: .released, pools: pools)
        let outcome = await svc.checkNeed(item("fd-9", blocks: ["fd-1"]), intake: id)
        XCTAssertEqual(outcome?.results.map(\.account), ["Work"])
        XCTAssertEqual(commands.runs, 1)
    }

    func testCheckAgainRecordsOutcomeWithoutWriting() async throws {
        let br = BrRecorder()
        let (svc, id, _) = try released(br)
        let outcome = await svc.checkNeed(item("fd-9"), intake: id)
        XCTAssertEqual(outcome?.passed, true)
        XCTAssertEqual(svc.lastProbe["fd-9"], outcome)
        XCTAssertTrue(br.writes.isEmpty)
    }

    func testMergeMovesEdges() async throws {
        let br = BrRecorder()
        let (svc, id, _) = try released(br)
        let result = await svc.mergeNeed(item("fd-9", blocks: ["fd-1", "fd-2"]), into: item("fd-8"), intake: id)
        XCTAssertEqual(result, .met)
        XCTAssertEqual(br.writes.map { Array($0.prefix(4)) }, [
            ["dep", "add", "fd-1", "fd-8"],
            ["dep", "remove", "fd-1", "fd-9"],
            ["dep", "add", "fd-2", "fd-8"],
            ["dep", "remove", "fd-2", "fd-9"],
            ["close", "fd-9", "--reason", "merged into fd-8"],
        ])
    }

    func testPreReleaseMergeAddsEdgesAndDropsSource() async throws {
        let br = BrRecorder()
        let (svc, id, _) = try setUp(br, state: .review)
        let result = await svc.mergeNeed(item("new:n1", opIndex: 0, blocks: ["new:t1"]), into: item("new:n2", opIndex: 1), intake: id)
        XCTAssertEqual(result, .met)
        let patch = try XCTUnwrap(svc.intake(id)?.reviewPatch)
        XCTAssertEqual(patch.add, [.addEdge(from: .new("t1"), to: .new("n2"), kind: .blocks)])
        XCTAssertEqual(patch.remove, [0, 3])
        XCTAssertEqual(patch.redirect, [])
    }

    func testNotNeededClosesAfterRelease() async throws {
        let br = BrRecorder()
        let (svc, id, _) = try released(br)
        _ = await svc.markNeedNotNeeded(item("fd-9"), intake: id, reason: "switched vendor")
        XCTAssertEqual(br.writes.first.map { Array($0.prefix(4)) }, ["close", "fd-9", "--reason", "not needed: switched vendor"])

    }

    func testNotNeededDropsBeforeRelease() async throws {
        let (svc, id, _) = try setUp(BrRecorder(), state: .review)
        let result = await svc.markNeedNotNeeded(item("new:n1", opIndex: 0), intake: id, reason: "x")
        XCTAssertEqual(result, .met)
        XCTAssertEqual(svc.intake(id)?.reviewPatch?.remove, [0, 3])
    }

    func testNoteCommentsAfterRelease() async throws {
        let br = BrRecorder()
        let (svc, id, _) = try released(br)
        _ = await svc.addNeedNote(item("fd-9"), intake: id, note: "asked Sam")
        XCTAssertEqual(br.writes.first.map { Array($0.prefix(4)) }, ["comments", "add", "fd-9", "asked Sam"])

    }

    /// Final review F3: a note after release reaches the tasks that wait on the need too, so the
    /// next agent to pick one up reads it.
    func testNoteAfterReleaseReachesEachDependent() async throws {
        let br = BrRecorder()
        let (svc, id, _) = try released(br)
        let result = await svc.addNeedNote(item("fd-9", blocks: ["fd-1", "fd-2"]), intake: id, note: "asked Sam")
        XCTAssertEqual(result, .met)
        XCTAssertEqual(br.writes.map { Array($0.prefix(4)) }, [
            ["comments", "add", "fd-9", "asked Sam"],
            ["comments", "add", "fd-1", "Note on need fd-9 (Key): asked Sam"],
            ["comments", "add", "fd-2", "Note on need fd-9 (Key): asked Sam"],
        ])
    }

    func testNoteThatMissesADependentSaysSo() async throws {
        let br = BrRecorder()
        let (svc, id, _) = try released(br)
        br.failComment = "fd-2"
        let result = await svc.addNeedNote(item("fd-9", blocks: ["fd-1", "fd-2"]), intake: id, note: "asked Sam")
        guard case .failed(let message) = result else { return XCTFail("\(result)") }
        XCTAssertTrue(message.contains("fd-2"), message)
        XCTAssertEqual(br.writes.count, 3, "every dependent is still tried")
    }

    func testNoteAppendsToDescriptionBeforeRelease() async throws {
        let (svc, id, _) = try setUp(BrRecorder(), state: .review)
        let result = await svc.addNeedNote(item("new:n1", opIndex: 0), intake: id, note: "asked Sam")
        XCTAssertEqual(result, .met)
        guard case .createBead(let bead)? = svc.reviewOps(id).first else { return XCTFail("not a create") }
        XCTAssertEqual(bead.description, "d\n\nNote: asked Sam")
    }

    /// Final review F3: Mark met folds the need's notes (its comments, and any added to its
    /// description before release) into each dependent's "met" comment, with the click's own note.
    func testMarkMetFoldsNotesIntoDependentComments() async throws {
        let br = BrRecorder()
        let description = NeedBlock.appending(Need(kind: .approval, source: .declared),
                                              to: "Legal must approve.\n\nNote: Sam is out until Monday")
        let show: [[String: Any]] = [["id": "fd-9", "description": description,
                                      "comments": [["id": 1, "text": "asked Sam"], ["id": 2, "text": "Sam said yes"]]]]
        br.shows["fd-9"] = String(decoding: try JSONSerialization.data(withJSONObject: show), as: UTF8.self)
        let (svc, id, _) = try released(br)
        let approval = Need(kind: .approval, source: .declared)
        let result = await svc.markNeedMet(item("fd-9", need: approval, blocks: ["fd-1"]), intake: id, note: "approved in #legal")
        XCTAssertEqual(result, .met)
        XCTAssertEqual(br.writes.map { Array($0.prefix(4)) }, [
            ["close", "fd-9", "--reason", "met: approved in #legal"],
            ["comments", "add", "fd-1",
             "Need fd-9 met: approved in #legal\n\nNotes on the need:\n- Sam is out until Monday\n- asked Sam\n- Sam said yes"],
        ])
    }

    /// A probe need's optional note rides along with the probe's result.
    func testMarkMetProbeNeedKeepsTheNote() async throws {
        let br = BrRecorder()
        let (svc, id, _) = try released(br)
        let result = await svc.markNeedMet(item("fd-9", blocks: ["fd-1"]), intake: id, note: "rotated today")
        XCTAssertEqual(result, .met)
        XCTAssertEqual(br.writes.first.map { Array($0.prefix(4)) },
                       ["close", "fd-9", "--reason", "probe passed: Work, Field Team; rotated today"])
    }
}
