import FleetKit
import XCTest

/// `flightdeck intake …` and `swarm …`, driven frame by frame over `FakeTransport` through the
/// real `CLIRunner`: what each verb sends, prints and exits with.
final class IntakeCommandsTests: XCTestCase {
    private let projectID = UUID()
    private let intakeID = UUID(uuidString: "ABCD1234-0000-0000-0000-000000000000")!
    private var out: [String] = []
    private var err: [String] = []
    private var code: Int32?
    private var scheduled: [(TimeInterval, () -> Void)] = []
    private var stdout: String { out.joined(separator: "\n") }
    private var stderr: String { err.joined(separator: "\n") }

    private func summary(_ state: String = "review", attention: Bool = true) -> WireIntakeSummary {
        WireIntakeSummary(id: intakeID, title: "Fix login", state: state, needsAttention: attention, now: "Review",
                          releasedTaskCount: nil, createdAt: Date(timeIntervalSince1970: 0))
    }

    private func fleet(intakes: [WireIntakeSummary]? = nil, canCreate: Bool? = true, swarm: WireSwarm? = nil) -> FleetSnapshot {
        FleetSnapshot(projects: [WireProject(id: projectID, name: "app", path: "/w/app", intakes: intakes ?? [summary()],
                                             swarm: swarm, canCreateIntake: canCreate)])
    }

    private func detail(_ configure: (inout WireIntakeDetail) -> Void = { _ in }) -> WireIntakeDetail {
        var d = WireIntakeDetail(etag: "e", project: projectID, summary: summary(), intent: "fix the login",
                                 servedAt: Date(timeIntervalSince1970: 0), steer: true, choose: true, editRounds: true,
                                 structuredQuestions: true, threads: true, retry: true, review: true, blockerReply: true)
        configure(&d)
        return d
    }

    private func task(op: Int, id: String, title: String, shown: String? = nil, dropped: Bool = false, undo: Int? = nil,
                      drift: WireTaskDrift? = nil, blocker: WireTaskBlocker? = nil) -> WireReviewTask {
        WireReviewTask(op: op, id: id, title: title, origin: "new", isDropped: dropped, undoOp: undo, drift: drift,
                       shownID: shown, blocker: blocker)
    }

    private func review(_ tasks: [WireReviewTask], canRelease: Bool = true, help: String? = nil) -> WireReleaseReview {
        WireReleaseReview(state: "review", summary: "\(tasks.count) new tasks", canRelease: canRelease, releaseHelp: help,
                          releaseButton: "Release \(tasks.count) New Tasks", confirmation: "Writes tasks.", tasks: tasks)
    }

    @discardableResult
    private func run(_ args: String..., fleet snapshot: FleetSnapshot? = nil, transport: FakeTransport = FakeTransport(),
                     isTTY: Bool = false) -> (CLIRunner, FakeTransport) {
        let invocation: CLIInvocation
        do { invocation = try CLIArguments.parse(args) } catch {
            XCTFail("parse \(args): \(error)")
            return (CLIRunner(invocation: CLIInvocation(command: .help()), transport: transport,
                              context: CLIContext(selfID: nil, cwd: "/w/app", json: false, isTTY: isTTY),
                              out: { _ in }, err: { _ in }, finish: { _ in }, schedule: { _, _ in }), transport)
        }
        let runner = CLIRunner(invocation: invocation, transport: transport,
                               context: CLIContext(selfID: nil, cwd: "/w/app", json: false, isTTY: isTTY),
                               out: { self.out.append($0) }, err: { self.err.append($0) },
                               finish: { self.code = $0 }, schedule: { self.scheduled.append(($0, $1)) })
        runner.run()
        transport.push(.snapshot(seq: 1, fleet: snapshot ?? fleet(), reason: .initial))
        return (runner, transport)
    }

    /// The `n`th frame the runner sent, as a request or a command.
    private func sentRequest(_ t: FakeTransport, _ n: Int = 0) -> (cid: Int, request: FleetRequest)? {
        let all = t.sent.compactMap { frame -> (Int, FleetRequest)? in if case .req(let cid, let r) = frame { (cid, r) } else { nil } }
        return all.indices.contains(n) ? all[n] : nil
    }
    private func sentCommand(_ t: FakeTransport) -> (cid: Int, command: FleetCommand)? {
        for frame in t.sent.reversed() { if case .cmd(let cid, let c) = frame { return (cid, c) } }
        return nil
    }

    // MARK: ls and show

    func testLsPrintsEachProjectsIntakesAndSwarm() {
        let swarm = WireSwarm(state: "running", summary: "2 agents", banner: nil, agents: [], meters: [], waiting: 0)
        run("intake", "ls", fleet: fleet(swarm: swarm), isTTY: true)
        XCTAssertEqual(code, 0)
        XCTAssertTrue(stdout.contains("app: Flight Control on · new intakes: yes · swarm running: 2 agents"), stdout)
        XCTAssertTrue(stdout.contains("ABCD1234  review  yes"), stdout)
        XCTAssertTrue(stdout.contains("Fix login"), stdout)
    }

    func testLsSaysFlightControlIsOffAndNeedsNoRequest() {
        let off = FleetSnapshot(projects: [WireProject(id: projectID, name: "app", path: "/w/app")])
        let (_, t) = run("intake", "ls", fleet: off, isTTY: true)
        XCTAssertEqual(stdout, "app: Flight Control off")
        XCTAssertTrue(t.sent.isEmpty, "ls reads the snapshot it already has")
    }

    func testLsJSONCarriesTheCreateFlagAndSwarm() throws {
        let swarm = WireSwarm(state: "paused", summary: "paused", banner: nil, agents: [], meters: [], waiting: 0)
        run("intake", "ls", "app", fleet: fleet(canCreate: true, swarm: swarm))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(stdout.utf8)) as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["flightControl"] as? Bool, true)
        XCTAssertEqual(rows[0]["canCreateIntake"] as? Bool, true)
        XCTAssertEqual((rows[0]["swarm"] as? [String: Any])?["state"] as? String, "paused")
        XCTAssertEqual((rows[0]["intakes"] as? [[String: Any]])?.count, 1)
    }

    func testShowByTitleAsksForTheDetailAndPrintsIt() throws {
        let (_, t) = run("intake", "show", "Fix login", isTTY: true)
        let (cid, request) = try XCTUnwrap(sentRequest(t))
        XCTAssertEqual(request, .intakeDetail(id: intakeID, ifNot: nil))
        t.push(.intakeDetail(cid: cid, detail()))
        XCTAssertEqual(code, 0)
        XCTAssertTrue(stdout.contains("Fix login") && stdout.contains("needs you") && stdout.contains("fix the login"), stdout)
        XCTAssertTrue(stdout.contains("takes from the command line: steer, choose"), stdout)
    }

    func testShowReviewJSONIsTheRawReply() throws {
        let (_, t) = run("intake", "show", "abcd", "--review", "--json")
        let (cid, request) = try XCTUnwrap(sentRequest(t))
        XCTAssertEqual(request, .intakeReview(id: intakeID))
        let r = review([task(op: 0, id: "new:a", title: "One")])
        t.push(.intakeReview(cid: cid, r))
        XCTAssertEqual(try JSONDecoder().decode(WireReleaseReview.self, from: Data(stdout.utf8)), r)
    }

    func testShowPlanPrintsTheMarkdown() throws {
        let (_, t) = run("intake", "show", "abcd", "--plan", "--checkpoint", "2", isTTY: true)
        let (cid, request) = try XCTUnwrap(sentRequest(t))
        XCTAssertEqual(request, .intakePlan(id: intakeID, checkpoint: 2, changes: false))
        t.push(.intakePlan(cid: cid, WireIntakePlan(checkpoint: 2, roundName: "Refine 1", editsVersion: "v", markdown: "# Plan\n\nDo it.")))
        XCTAssertTrue(stdout.contains("# checkpoint 2 · Refine 1") && stdout.contains("Do it."), stdout)
    }

    // MARK: naming

    func testAnAmbiguousIntakeNameListsTheCandidatesAndExits2() {
        let twin = WireIntakeSummary(id: UUID(), title: "Fix login", state: "review", needsAttention: false, createdAt: Date())
        let (_, t) = run("intake", "show", "Fix login", fleet: fleet(intakes: [summary(), twin]))
        XCTAssertEqual(code, 2)
        XCTAssertTrue(stderr.contains("matches 2 intakes") && stderr.contains(intakeID.uuidString) && stderr.contains(twin.id.uuidString), stderr)
        XCTAssertTrue(t.sent.isEmpty)
    }

    func testAnUnknownIntakeExits2() {
        run("intake", "show", "nothing-like-it")
        XCTAssertEqual(code, 2)
        XCTAssertTrue(stderr.contains("no intake matches \"nothing-like-it\""), stderr)
    }

    // MARK: create

    func testCreateMintsAnIdSendsTheIntentAndPrintsTheId() throws {
        let token = UUID()
        let (_, t) = run("intake", "create", "app", "--token", token.uuidString, "--", "fix", "the", "login", isTTY: true)
        let (cid, command) = try XCTUnwrap(sentCommand(t))
        guard case .intakeCreate(let id, let sentToken, let project, let intent, let allowed) = command else { return XCTFail("\(command)") }
        XCTAssertNil(allowed, "outside paths are not granted unless asked for")
        XCTAssertEqual(project, projectID)
        XCTAssertEqual(intent, "fix the login")
        XCTAssertEqual(sentToken, token, "--token is the idempotency key")
        t.push(.ack(cid: cid))
        XCTAssertEqual(code, 0)
        XCTAssertEqual(stdout, id.uuidString)
    }

    private let outsideMessage = """
        This request names files outside the project that planning cannot read:
          /etc/hosts
          /Users/me/a b.md
        Resubmit with --allow-named-paths to let planning read these paths read-only.
        paths: ["/etc/hosts","/Users/me/a b.md"]
        """

    func testAllowNamedPathsParses() throws {
        XCTAssertEqual(try CLIArguments.parse(["intake", "create", "app", "--allow-named-paths", "--", "read", "/etc/hosts"]).command,
                       .intake(IntakeCommand(.create(project: "app", intent: "read /etc/hosts", allowNamedPaths: true), token: nil)))
    }

    /// Without the flag the Mac's sentence is the whole refusal, without its machine-readable line.
    func testWithoutTheFlagTheMacsSentenceIsPrintedAndNothingIsGranted() throws {
        let (_, t) = run("intake", "create", "app", "--", "read", "/etc/hosts")
        let (cid, command) = try XCTUnwrap(sentCommand(t))
        guard case .intakeCreate(_, _, _, _, nil) = command else { return XCTFail("\(command)") }
        t.push(.err(cid: cid, code: "named_paths_outside", message: outsideMessage))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(stderr, "flightdeck: " + NamedPathsRefusal.sentence(ofMessage: outsideMessage))
        XCTAssertFalse(stderr.contains("paths: ["))
        XCTAssertEqual(t.sent.count, 1, "nothing was resent")
    }

    /// With the flag: first without a grant, then exactly the list the Mac showed, under a fresh token.
    func testWithTheFlagItPrintsWhatItGrantsAndResendsExactlyThatListUnderAFreshToken() throws {
        let (_, t) = run("intake", "create", "app", "--allow-named-paths", "--", "read", "/etc/hosts", isTTY: true)
        let (cid, first) = try XCTUnwrap(sentCommand(t))
        guard case .intakeCreate(let id, let token, _, _, nil) = first else { return XCTFail("\(first)") }
        t.push(.err(cid: cid, code: "named_paths_outside", message: outsideMessage))
        XCTAssertEqual(stderr, "flightdeck: Granting read-only access to: /etc/hosts, /Users/me/a b.md")
        let (second, resent) = try XCTUnwrap(sentCommand(t))
        guard case .intakeCreate(let sameID, let freshToken, _, _, let allowed) = resent else { return XCTFail("\(resent)") }
        XCTAssertEqual(sameID, id)
        XCTAssertNotEqual(freshToken, token)
        XCTAssertEqual(allowed, ["/etc/hosts", "/Users/me/a b.md"])
        XCTAssertNil(code)
        t.push(.ack(cid: second))
        XCTAssertEqual(code, 0)
        XCTAssertEqual(stdout, id.uuidString)
    }

    /// A path never shared is not granted by a flag: the Mac's refusal is the answer.
    func testADeniedPathIsNotGrantedByTheFlag() throws {
        let (_, t) = run("intake", "create", "app", "--allow-named-paths", "--", "read", "~/.ssh/id_ed25519")
        let (cid, _) = try XCTUnwrap(sentCommand(t))
        t.push(.err(cid: cid, code: "named_path_denied", message: "This request names paths that are never shared with planning:\n  /h/.ssh/id_ed25519: it is your SSH keys\npaths: [\"/h/.ssh/id_ed25519\"]"))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(stderr.contains("never shared"))
        XCTAssertEqual(t.sent.count, 1, "no resend")
    }

    func testTheCLIClaimsTheNamedPathsCapability() throws {
        let command = try CLIArguments.parse(["intake", "create", "app", "--", "x"]).command
        XCTAssertTrue(command.advertisedCaps.contains(FleetCapability.namedPaths))
    }

    func testCreateSaysWhenFlightControlIsOff() {
        let off = FleetSnapshot(projects: [WireProject(id: projectID, name: "app", path: "/w/app", canCreateIntake: true)])
        let (_, t) = run("intake", "create", "app", "--", "x", fleet: off)
        XCTAssertEqual(code, 1)
        XCTAssertEqual(stderr, "flightdeck: Flight Control is off for app. Turn it on in the project's settings first.")
        XCTAssertTrue(t.sent.isEmpty, "checked before anything is sent")
    }

    func testCreateSaysWhenThisFlightDeckCannot() {
        let (_, t) = run("intake", "create", "app", "--", "x", fleet: fleet(canCreate: nil))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(stderr.contains("too old"), stderr)
        XCTAssertTrue(t.sent.isEmpty)
    }

    func testARefusalIsOneSentenceAndUnderJSONCarriesTheCode() throws {
        let (_, t) = run("intake", "create", "app", "--json", "--", "x")
        let (cid, _) = try XCTUnwrap(sentCommand(t))
        t.push(.err(cid: cid, code: "empty_intent"))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(stderr, "flightdeck: An intake needs an intent: say what you want done.")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(stdout.utf8)) as? [String: Any])
        XCTAssertEqual(json["code"] as? String, "empty_intent")
        XCTAssertEqual(json["ok"] as? Bool, false)
    }

    func testWithoutJSONARefusalPrintsNothingOnStdout() throws {
        let (_, t) = run("intake", "retry", "abcd", isTTY: true)
        let (cid, _) = try XCTUnwrap(sentRequest(t))
        t.push(.intakeDetail(cid: cid, detail()))
        let (cmdCid, _) = try XCTUnwrap(sentCommand(t))
        t.push(.err(cid: cmdCid, code: "intake_moved_on"))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(stderr, "flightdeck: The intake is not in a state that takes this any more; it has moved on.")
        XCTAssertEqual(stdout, "")
    }

    // MARK: wait

    func testWaitReturnsAtOnceWhenTheIntakeIsAlreadyThere() {
        run("intake", "wait", "abcd", "--state", "review")
        XCTAssertEqual(code, 0)
        XCTAssertTrue(stdout.contains("\"state\":\"review\""), stdout)
    }

    func testWaitFollowsTheEventStreamUntilTheState() throws {
        let (_, t) = run("intake", "wait", "abcd", "--state", "released,failed", "--timeout", "30m", fleet: fleet(intakes: [summary("shaping", attention: false)]))
        XCTAssertNil(code)
        XCTAssertEqual(scheduled.first?.0, 1800)
        t.push(.event(seq: 2, .projectIntakes(project: projectID, intakes: [summary("review")])))
        XCTAssertNil(code, "review is not what it waits for")
        t.push(.event(seq: 3, .projectIntakes(project: projectID, intakes: [summary("released", attention: false)])))
        XCTAssertEqual(code, 0)
        XCTAssertTrue(stdout.contains("\"state\":\"released\""), stdout)
    }

    func testWaitAttentionReturnsWhenTheIntakeNeedsYou() {
        let (_, t) = run("intake", "wait", "abcd", "--attention", fleet: fleet(intakes: [summary("shaping", attention: false)]))
        XCTAssertNil(code)
        t.push(.event(seq: 2, .projectIntakes(project: projectID, intakes: [summary("needsAnswers", attention: true)])))
        XCTAssertEqual(code, 0)
    }

    func testWaitTimesOutWithExit124() throws {
        run("intake", "wait", "abcd", "--state", "released", "--timeout", "90s")
        XCTAssertNil(code)
        let timer = try XCTUnwrap(scheduled.first)
        XCTAssertEqual(timer.0, 90)
        timer.1()
        XCTAssertEqual(code, 124)
        XCTAssertTrue(stderr.contains("timed out waiting for the intake to reach released"), stderr)
    }

    func testAnEventAfterTheTimeoutChangesNothing() throws {
        let (_, t) = run("intake", "wait", "abcd", "--state", "released", "--timeout", "1s")
        try XCTUnwrap(scheduled.first).1()
        t.push(.event(seq: 2, .projectIntakes(project: projectID, intakes: [summary("released")])))
        XCTAssertEqual(code, 124)
        XCTAssertEqual(out, [])
    }

    func testWaitFailsWhenTheIntakeLeavesTheList() {
        let (_, t) = run("intake", "wait", "abcd", "--state", "released")
        t.push(.event(seq: 2, .projectIntakes(project: projectID, intakes: [])))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(stderr.contains("gone"), stderr)
    }

    func testWaitForDiscardedSucceedsWhenTheIntakeIsRemoved() {
        let (_, t) = run("intake", "wait", "abcd", "--state", "discarded")
        t.push(.event(seq: 2, .projectIntakes(project: projectID, intakes: [])))
        XCTAssertEqual(code, 0)
    }

    func testWaitSurvivesADisconnectAndResumes() {
        let (_, t) = run("intake", "wait", "abcd", "--state", "released", fleet: fleet(intakes: [summary("shaping", attention: false)]))
        t.ready()
        t.onDisconnect?(nil)
        XCTAssertNil(code, "a restart is waited out, not failed")
        XCTAssertEqual(scheduled.count, 1, "a reconnect is scheduled")
    }

    // MARK: review verbs: task naming and the op index

    private let tasks: [WireReviewTask] = [
        WireReviewTask(op: 0, id: "new:aa11", title: "Add login", origin: "new", shownID: "T-1"),
        WireReviewTask(op: 1, id: "new:bb22", title: "Fix logout", origin: "new", isDropped: true, undoOp: 3, shownID: "T-2"),
        WireReviewTask(op: 2, id: "fd-9", title: "Old thing", origin: "edit", drift: WireTaskDrift(kind: "drifted", reason: "moved"), shownID: "fd-9"),
    ]

    /// Answers the gate's detail read and then the review read, and returns what was sent after.
    private func answerReads(_ t: FakeTransport, detail d: WireIntakeDetail? = nil, review r: WireReleaseReview? = nil) throws {
        let (cid, request) = try XCTUnwrap(sentRequest(t))
        XCTAssertEqual(request, .intakeDetail(id: intakeID, ifNot: nil))
        t.push(.intakeDetail(cid: cid, d ?? detail()))
        guard let r else { return }
        let (rcid, rrequest) = try XCTUnwrap(sentRequest(t, 1))
        XCTAssertEqual(rrequest, .intakeReview(id: intakeID))
        t.push(.intakeReview(cid: rcid, r))
    }

    func testDropSendsTheTasksStableOpIndex() throws {
        let (_, t) = run("intake", "drop", "abcd", "T-1")
        try answerReads(t, review: review(tasks))
        let (cid, command) = try XCTUnwrap(sentCommand(t))
        guard case .intakeReviewOp(let id, _, let op, let action) = command else { return XCTFail("\(command)") }
        XCTAssertEqual(id, intakeID)
        XCTAssertEqual(op, 0)
        XCTAssertEqual(action, "drop")
        t.push(.ack(cid: cid))
        XCTAssertEqual(code, 0)
    }

    func testRestoreSendsTheUndoOpOfADroppedTask() throws {
        let (_, t) = run("intake", "restore", "abcd", "Fix logout")
        try answerReads(t, review: review(tasks))
        guard case .intakeReviewOp(_, _, let op, let action)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(op, 3, "the drop that took it, not the row's own op")
        XCTAssertEqual(action, "restore")
    }

    func testConfirmNeedsDrift() throws {
        let (_, t) = run("intake", "confirm", "abcd", "fd-9")
        try answerReads(t, review: review(tasks))
        guard case .intakeReviewOp(_, _, let op, let action)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(op, 2)
        XCTAssertEqual(action, "confirm")
    }

    func testStateMismatchesAreSaidBeforeAnythingIsSent() throws {
        let (_, t) = run("intake", "restore", "abcd", "T-1")
        try answerReads(t, review: review(tasks))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(stderr.contains("is not dropped"), stderr)
        XCTAssertNil(sentCommand(t))
    }

    func testAnUnknownOrAmbiguousTaskExits2() throws {
        let (_, t) = run("intake", "drop", "abcd", "nothing")
        try answerReads(t, review: review(tasks))
        XCTAssertEqual(code, 2)
        XCTAssertTrue(stderr.contains("no task matches \"nothing\""), stderr)
        XCTAssertNil(sentCommand(t))
    }

    func testAnOlderMacIsToldSoBeforeTheUnknownOpIsSent() throws {
        let (_, t) = run("intake", "release", "abcd")
        try answerReads(t, detail: detail { $0.review = nil })
        XCTAssertEqual(code, 1)
        XCTAssertTrue(stderr.contains("too old"), stderr)
        XCTAssertNil(sentCommand(t), "an older Mac drops the socket on an op it does not know")
    }

    // MARK: release and send-back

    func testReleaseAcksOnceStarted() throws {
        let (_, t) = run("intake", "release", "abcd")
        try answerReads(t)
        let (cid, command) = try XCTUnwrap(sentCommand(t))
        guard case .intakeRelease(let id, _) = command else { return XCTFail("\(command)") }
        XCTAssertEqual(id, intakeID)
        t.push(.ack(cid: cid))
        XCTAssertEqual(code, 0)
    }

    func testABlockedReleaseSaysWhyInTheGatesWords() throws {
        let (_, t) = run("intake", "release", "abcd")
        try answerReads(t)
        let (cid, _) = try XCTUnwrap(sentCommand(t))
        t.push(.err(cid: cid, code: "release_blocked"))
        let (rcid, request) = try XCTUnwrap(sentRequest(t, 1))
        XCTAssertEqual(request, .intakeReview(id: intakeID))
        t.push(.intakeReview(cid: rcid, review(tasks, canRelease: false, help: "Confirm or drop 1 drifted task.")))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(stderr, "flightdeck: The release gate is shut. Confirm or drop 1 drifted task.")
    }

    func testSendBackResolvesChosenTasksToNodeIds() throws {
        let (_, t) = run("intake", "send-back", "abcd", "--note", "split it", "--chosen", "T-1", "--chosen", "fd-9")
        try answerReads(t, review: review(tasks))
        guard case .intakeSendBack(_, _, let note, let chosen)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(note, "split it")
        XCTAssertEqual(chosen, ["new:aa11", "fd-9"])
    }

    func testSendBackWithNoChosenTasksNeedsNoReview() throws {
        let (_, t) = run("intake", "send-back", "abcd", "--note", "again")
        try answerReads(t)
        guard case .intakeSendBack(_, _, let note, let chosen)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(note, "again")
        XCTAssertEqual(chosen, [])
        XCTAssertNil(sentRequest(t, 1), "nothing to resolve, so no review read")
    }

    func testTheMacsOwnSendBackSentenceIsSaidAsItCame() throws {
        let (_, t) = run("intake", "send-back", "abcd")
        try answerReads(t)
        let (cid, _) = try XCTUnwrap(sentCommand(t))
        t.push(.err(cid: cid, code: "refused: Write a note saying what to change."))
        XCTAssertEqual(stderr, "flightdeck: Write a note saying what to change.")
    }

    // MARK: reply

    func testReplyBuildsTheAnswersAndNamesTheCurrentBlock() throws {
        let blocker = WireTaskBlocker(key: "block-key", agentName: "swarm-1", summary: "pick one", fields: [
            WireBlockerField(id: "pick", label: "Pick", kind: "choice", options: ["red", "blue"]),
        ])
        let blocked = [task(op: 0, id: "fd-3", title: "Paint it", shown: "fd-3", blocker: blocker)]
        let (_, t) = run("intake", "reply", "abcd", "Paint it", "--field", "pick=blue", "--note", "thanks")
        try answerReads(t, review: review(blocked))
        guard case .intakeBlockerReply(_, _, let task, let key, let answers, let note)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(task, "fd-3")
        XCTAssertEqual(key, "block-key")
        XCTAssertEqual(answers, ["pick": ["blue"]])
        XCTAssertEqual(note, "thanks")
    }

    func testReplyToATaskThatIsNotBlockedSaysSo() throws {
        let (_, t) = run("intake", "reply", "abcd", "T-1", "--note", "hi")
        try answerReads(t, review: review(tasks))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(stderr.contains("is not blocked"), stderr)
        XCTAssertNil(sentCommand(t))
    }

    // MARK: planning

    func testAnswerSendsTheRoundAndDigestTheDetailHolds() throws {
        let q = WireStructuredQuestion(id: "q1", text: "Which?", kind: "single",
                                       options: [WireOption(id: "a", label: "A"), WireOption(id: "b", label: "B")], recommended: ["a"])
        let open = WireQuestions(open: ["Which?"], round: 2, structured: [q], digest: "dg")
        let (_, t) = run("intake", "answer", "abcd", "--answer", "q1=B")
        try answerReads(t, detail: detail { $0.questions = open })
        guard case .intakeAnswer(_, _, let round, let digest, let answers)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(round, 2)
        XCTAssertEqual(digest, "dg")
        XCTAssertEqual(answers, [WireStructuredAnswer(questionID: "q1", selected: ["b"])])
    }

    func testAnswerWithNoOpenRoundSaysTheyAreGone() throws {
        let (_, t) = run("intake", "answer", "abcd", "--recommended")
        try answerReads(t)
        XCTAssertEqual(code, 1)
        XCTAssertTrue(stderr.contains("no longer open"), stderr)
    }

    func testTapeExtendNamesTheStageTheTapeAllows() throws {
        let board = WireBoard(nowName: "Refine 1", nowChip: "", clockCaption: "", stopsAt: "Review", callingAt: "", defaultPlay: "step",
                              controls: WireControls(enabled: ["step", "extend"], extendStage: "refine", trimStage: nil))
        let (_, t) = run("intake", "tape", "abcd", "extend")
        try answerReads(t, detail: detail { $0.board = board })
        guard case .intakeTape(_, _, let command, let stage)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(command, "extend")
        XCTAssertEqual(stage, "refine")
    }

    func testTapeKeyTheTapeDoesNotAllowIsRefusedWithTheLiveKeys() throws {
        let board = WireBoard(nowName: "Refine 1", nowChip: "", clockCaption: "", stopsAt: "Review", callingAt: "", defaultPlay: "step",
                              controls: WireControls(enabled: ["pause", "next-major"]))
        let (_, t) = run("intake", "tape", "abcd", "to-review")
        try answerReads(t, detail: detail { $0.board = board })
        XCTAssertEqual(code, 1)
        XCTAssertTrue(stderr.contains("to-review isn't available") && stderr.contains("pause"), stderr)
        XCTAssertNil(sentCommand(t))
    }

    func testChooseSendsTheWireFidelity() throws {
        let (_, t) = run("intake", "choose", "abcd", "single-task")
        try answerReads(t)
        guard case .intakeChoose(_, _, let preset)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(preset, IntakeArguments.singleTaskPreset)
    }

    func testStartUsesTheStockRoundsAsConfigAndBase() throws {
        let seat = WireSeat(choice: WireModelChoice(agent: "claude", model: "m", effort: "high"))
        let stock = WireRoundConfig(drafters: [seat], integrator: seat, encoder: seat, refinementCap: 3, polishCap: 2,
                                    freshEyesAndDedup: true, defaultPlay: "step", customized: false)
        let choice = WireChoice(presets: [WirePresetOption(preset: "sketch", config: stock)])
        let (_, t) = run("intake", "start", "abcd", "sketch")
        try answerReads(t, detail: detail { $0.choice = choice })
        guard case .intakeStart(_, _, let preset, let config, let base)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(preset, "sketch")
        XCTAssertEqual(config, stock)
        XCTAssertEqual(base, stock)
    }

    func testRoundsEditsTheCurrentConfigsCaps() throws {
        let seat = WireSeat(choice: WireModelChoice(agent: "claude", model: "m", effort: "high"))
        let current = WireRoundConfig(drafters: [seat], integrator: seat, encoder: seat, refinementCap: 3, polishCap: 2,
                                      freshEyesAndDedup: true, defaultPlay: "step", customized: false)
        let (_, t) = run("intake", "rounds", "abcd", "--refinement-cap", "5", "--fresh-eyes", "off")
        try answerReads(t, detail: detail { $0.roundConfig = current })
        guard case .intakeRounds(_, _, let config, let base)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(base, current)
        XCTAssertEqual(config.refinementCap, 5)
        XCTAssertEqual(config.polishCap, 2)
        XCTAssertFalse(config.freshEyesAndDedup)
    }

    func testNoteAddsWithAFreshNoteId() throws {
        let (_, t) = run("intake", "note", "abcd", "tighten the scope", "--kind", "must-change")
        try answerReads(t)
        guard case .intakeNote(_, _, _, let kind, let text, let checkpoint, _, _)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(kind, "mustChange")
        XCTAssertEqual(text, "tighten the scope")
        XCTAssertNil(checkpoint)
    }

    // MARK: threads and diffs

    private let threadID = UUID(uuidString: "11112222-0000-0000-0000-000000000000")!
    private func thread() -> WireThreadSummary { WireThreadSummary(id: threadID, title: "Why two stages?", status: "needsYou") }
    private func plan() -> WireIntakePlan {
        WireIntakePlan(checkpoint: 1, roundName: "Draft", editsVersion: "v", markdown: "x", threads: [thread()])
    }

    func testThreadSendOpensANewThreadUnderItsToken() throws {
        let token = UUID()
        let (_, t) = run("intake", "thread", "send", "abcd", "why?", "--token", token.uuidString, isTTY: true)
        try answerReads(t)
        let (cid, command) = try XCTUnwrap(sentCommand(t))
        guard case .intakeThreadSend(_, let sent, let thread, _, let text) = command else { return XCTFail("\(command)") }
        XCTAssertNil(thread)
        XCTAssertEqual(sent, token)
        XCTAssertEqual(text, "why?")
        t.push(.ack(cid: cid))
        XCTAssertEqual(stdout, token.uuidString, "the new thread's id is the token that opened it")
    }

    func testThreadReplyResolvesTheThreadByTitleThroughThePlan() throws {
        let (_, t) = run("intake", "thread", "send", "abcd", "and then?", "--thread", "Why two stages?")
        try answerReads(t)
        let (pcid, request) = try XCTUnwrap(sentRequest(t, 1))
        XCTAssertEqual(request, .intakePlan(id: intakeID, checkpoint: nil, changes: false))
        t.push(.intakePlan(cid: pcid, plan()))
        guard case .intakeThreadSend(_, _, let thread, _, _)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(thread, threadID)
    }

    func testDiffAcceptTakesTheOnlyPendingDiff() throws {
        let diffID = UUID()
        let pending = WirePendingDiff(id: diffID, thread: threadID, checkpoint: 1, old: "a", new: "b", state: "pending")
        let decided = WirePendingDiff(id: UUID(), thread: threadID, checkpoint: 1, old: "c", new: "d", state: "accepted")
        let (_, t) = run("intake", "diff", "accept", "abcd", "1111")
        try answerReads(t)
        let (pcid, _) = try XCTUnwrap(sentRequest(t, 1))
        t.push(.intakePlan(cid: pcid, plan()))
        let (gcid, get) = try XCTUnwrap(sentRequest(t, 2))
        XCTAssertEqual(get, .intakeThreadGet(id: intakeID, threadID: threadID, since: nil))
        t.push(.intakeThread(cid: gcid, WireThreadPage(thread: thread(), diffs: [decided, pending])))
        guard case .intakeDiffDecide(_, _, let thread, let diff, let accept)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(thread, threadID)
        XCTAssertEqual(diff, diffID)
        XCTAssertTrue(accept)
    }

    func testThreadAnswerNamesTheNewestTurnsSeq() throws {
        let q = WireStructuredQuestion(id: "q", text: "Which?", kind: "text")
        let turns = [WireThreadTurn(seq: 1, messageID: "m1", reply: "old", checkpoint: 1, startedAt: Date()),
                     WireThreadTurn(seq: 4, messageID: "m4", questions: [q], checkpoint: 1, startedAt: Date())]
        let (_, t) = run("intake", "thread", "answer", "abcd", "Why two stages?", "--answer", "q=because")
        try answerReads(t)
        let (pcid, _) = try XCTUnwrap(sentRequest(t, 1))
        t.push(.intakePlan(cid: pcid, plan()))
        let (gcid, _) = try XCTUnwrap(sentRequest(t, 2))
        t.push(.intakeThread(cid: gcid, WireThreadPage(thread: thread(), turns: turns)))
        guard case .intakeThreadAnswer(_, _, let id, let answers, let turn)? = sentCommand(t)?.command else { return XCTFail("not sent") }
        XCTAssertEqual(id, threadID)
        XCTAssertEqual(turn, 4)
        XCTAssertEqual(answers, [WireStructuredAnswer(questionID: "q", other: "because")])
    }

    // MARK: swarm

    func testSwarmPauseSendsTheProjectsId() throws {
        let swarm = WireSwarm(state: "running", summary: "", banner: nil, agents: [], meters: [], waiting: 0)
        let (_, t) = run("swarm", "pause", "app", fleet: fleet(swarm: swarm))
        let (cid, command) = try XCTUnwrap(sentCommand(t))
        XCTAssertEqual(command, .swarmPause(project: projectID))
        t.push(.ack(cid: cid))
        XCTAssertEqual(code, 0)
    }

    func testSwarmResumeOfAProjectWithNoSwarmSaysSo() {
        let (_, t) = run("swarm", "resume", ".")
        XCTAssertEqual(code, 1)
        XCTAssertEqual(stderr, "flightdeck: app has no swarm to resume.")
        XCTAssertTrue(t.sent.isEmpty)
    }

    func testSwarmRefusalUsesPlainWords() throws {
        let swarm = WireSwarm(state: "running", summary: "", banner: nil, agents: [], meters: [], waiting: 0)
        let (_, t) = run("swarm", "resume", "app", fleet: fleet(swarm: swarm))
        let (cid, _) = try XCTUnwrap(sentCommand(t))
        t.push(.err(cid: cid, code: "no_swarm"))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(stderr.hasPrefix("flightdeck: There is no swarm"), stderr)
    }

    func testAnUnknownProjectExits2() {
        run("swarm", "pause", "nowhere")
        XCTAssertEqual(code, 2)
        XCTAssertTrue(stderr.contains("no project matches \"nowhere\""), stderr)
    }
}
