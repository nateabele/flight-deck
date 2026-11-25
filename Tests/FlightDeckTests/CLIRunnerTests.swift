import FleetKit
import Network
import XCTest

final class FakeTransport: CLITransport {
    var onReady: (() -> Void)?
    var onFrame: ((ServerFrame) -> Void)?
    var onDisconnect: ((Error?) -> Void)?
    var connects: [Int] = []
    var sent: [ClientFrame] = []
    private var cid = 0
    func connect(lastSeq: Int) { connects.append(lastSeq) }
    func send(_ command: FleetCommand) -> Int { cid += 1; sent.append(.cmd(cid: cid, command)); return cid }
    func send(_ request: FleetRequest) -> Int { cid += 1; sent.append(.req(cid: cid, request)); return cid }
    func send(raw frame: ClientFrame) { sent.append(frame) }
    func disconnect() {}
    func push(_ frame: ServerFrame) { onFrame?(frame) }
    /// The socket reaching `.ready`. Never fired by `connect` itself, so a test says whether
    /// the Mac was reachable rather than getting it for free.
    func ready() { onReady?() }
}

final class CLIRunnerTests: XCTestCase {
    private let project = UUID()
    private let other = UUID()
    private let a = UUID()
    private var out: [String] = []
    private var err: [String] = []
    private var code: Int32?
    private var scheduled: [(TimeInterval, () -> Void)] = []

    private func fleet(activity: String? = "busy", extra: [WireSession] = []) -> FleetSnapshot {
        FleetSnapshot(projects: [
            WireProject(id: project, name: "a", path: "/w/a",
                        sessions: [WireSession(id: a, title: "alpha", agent: "claude", activity: activity)] + extra),
            WireProject(id: other, name: "b", path: "/w/b"),
        ])
    }

    private func runner(_ args: String..., transport: FakeTransport, selfID: UUID? = nil,
                        json: Bool = true, isTTY: Bool = false) -> CLIRunner {
        // A parse failure is a test failure, not a crash that takes the rest of the suite with it.
        let invocation: CLIInvocation
        do { invocation = try CLIArguments.parse(args) } catch {
            XCTFail("parse \(args): \(error)")
            invocation = CLIInvocation(command: .help())
        }
        let r = CLIRunner(invocation: invocation, transport: transport,
                          context: CLIContext(selfID: selfID, cwd: "/w/a", json: json, isTTY: isTTY),
                          out: { self.out.append($0) }, err: { self.err.append($0) },
                          finish: { self.code = $0 }, schedule: { self.scheduled.append(($0, $1)) })
        r.run()
        return r
    }

    func testSendResolvesSelfAndFinishesOnAck() {
        let t = FakeTransport()
        _ = runner("send", "self", "hi", transport: t, selfID: a)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .cmd(let cid, .prompt(a, _, "hi", _)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertNil(code)
        t.push(.ack(cid: cid))
        XCTAssertEqual(code, 0)
    }

    func testARefusalIsExitOneWithTheWireCode() {
        let t = FakeTransport()
        _ = runner("close", "alpha", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .cmd(let cid, _) = t.sent.last else { return XCTFail() }
        t.push(.err(cid: cid, code: "out_of_scope"))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(err.joined().contains("out_of_scope"))
    }

    func testUnreachableBeforeSnapshotIsSixtyNine() {
        let t = FakeTransport()
        _ = runner("ls", transport: t)
        t.onDisconnect?(nil)
        XCTAssertEqual(code, 69)
    }

    func testSandboxRefusalEPERMIsSeventySeven() {
        let t = FakeTransport()
        _ = runner("ls", transport: t)
        t.onDisconnect?(NWError.posix(.EPERM))
        XCTAssertEqual(code, 77)
    }

    func testSandboxRefusalEACCESIsSeventySeven() {
        let t = FakeTransport()
        _ = runner("ls", transport: t)
        t.onDisconnect?(NWError.posix(.EACCES))
        XCTAssertEqual(code, 77)
    }

    /// Only the two sandbox-denial codes are 77 — every other disconnect before the Mac is
    /// reached (a missing socket file, say) is still "cannot reach" (69), not a misdiagnosed
    /// sandbox refusal.
    func testOtherDisconnectsBeforeReadyAreStillSixtyNine() {
        let t = FakeTransport()
        _ = runner("ls", transport: t)
        t.onDisconnect?(NWError.posix(.ENOENT))
        XCTAssertEqual(code, 69)
    }

    /// A sandbox refusal will not heal on retry, so unlike an ordinary drop, `tail` must not
    /// schedule a reconnect against it.
    func testTailNeverReconnectsAfterASandboxRefusal() {
        let t = FakeTransport()
        _ = runner("tail", transport: t)
        t.onDisconnect?(NWError.posix(.EPERM))
        XCTAssertEqual(code, 77)
        XCTAssertTrue(scheduled.isEmpty, "a sandbox refusal is final, never a reconnect candidate")
    }

    func testTailReconnectsAndResumesFromLastSeq() {
        let t = FakeTransport()
        _ = runner("tail", transport: t)
        t.push(.snapshot(seq: 5, fleet: fleet(), reason: .initial))
        t.push(.event(seq: 6, .unreadChanged(id: a, isUnread: true)))
        t.onDisconnect?(nil)
        XCTAssertNil(code, "tail outlives an app restart")
        XCTAssertEqual(scheduled.count, 1)
        scheduled[0].1()
        XCTAssertEqual(t.connects, [0, 6])
        XCTAssertEqual(out.count, 2)
    }

    func testTailSessionFilter() {
        let t = FakeTransport()
        _ = runner("tail", "--session", "alpha", "--no-snapshot", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        t.push(.event(seq: 2, .unreadChanged(id: UUID(), isUnread: true)))
        t.push(.event(seq: 3, .unreadChanged(id: a, isUnread: true)))
        XCTAssertEqual(out.count, 1)
        XCTAssertTrue(out[0].contains(a.uuidString))
    }

    func testWaitFinishesWhenActivityMatches() {
        let t = FakeTransport()
        _ = runner("wait", "alpha", "--for", "idle", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(activity: "busy"), reason: .initial))
        XCTAssertNil(code)
        t.push(.event(seq: 2, .activityChanged(id: a, activity: "idle", waitingFor: nil,
                                               subagentCount: 0, hasBackgroundWork: false)))
        XCTAssertEqual(code, 0)
    }

    func testWaitGone() {
        let t = FakeTransport()
        _ = runner("wait", "alpha", "--for", "gone", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        t.push(.event(seq: 2, .sessionRemoved(id: a)))
        XCTAssertEqual(code, 0)
    }

    func testNewPrintsTheSessionAddedInItsProject() {
        let t = FakeTransport()
        _ = runner("new", "/w/a", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .cmd(let cid, .newSession(project, nil, nil, nil, nil, nil, nil)) = t.sent.last else { return XCTFail("\(t.sent)") }
        t.push(.ack(cid: cid))
        let elsewhere = WireSession(id: UUID(), title: "x", agent: "claude")
        t.push(.event(seq: 2, .sessionAdded(elsewhere, project: other, at: 0)))
        XCTAssertNil(code, "a tab created in another project is not ours")
        let ours = WireSession(id: UUID(), title: "new", agent: "claude")
        t.push(.event(seq: 3, .sessionAdded(ours, project: project, at: 1)))
        XCTAssertEqual(code, 0)
        XCTAssertTrue(out.joined().contains(ours.id.uuidString))
    }

    func testAmbiguousTitleIsExitTwo() {
        let t = FakeTransport()
        let d1 = WireSession(id: UUID(), title: "dup", agent: "claude")
        let d2 = WireSession(id: UUID(), title: "dup", agent: "claude")
        _ = runner("close", "dup", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(extra: [d1, d2]), reason: .initial))
        XCTAssertEqual(code, 2)
        XCTAssertTrue(t.sent.isEmpty, "nothing is closed on a guess")
        XCTAssertTrue(err.joined().contains(d1.id.uuidString))
        XCTAssertTrue(err.joined().contains(d2.id.uuidString))
    }

    /// A hand-built question, not a capture: this tests the runner's index-to-label mapping,
    /// and `OpenPromptTests` already pins the parse against real captures.
    ///
    /// `kind: .prompt`, not `.toolCall`: `OpenPrompt.find` reads an `AskUserQuestion` as a
    /// question only off a `.prompt` item (see `OpenPromptTests`' `call(_:tool:kind:…)`), and a
    /// `.toolCall` would derive a permission dialog with no options to map.
    private func questionPage() -> TimelinePage {
        let input = #"{"questions":[{"question":"Pick","header":"H","multiSelect":false,"options":[{"label":"Red","description":"r"},{"label":"Blue","description":"b"}]}]}"#
        let item = TimelineItem(
            id: TimelineItem.identifier(offset: 0, index: 0), kind: .prompt, status: .complete,
            body: .init(text: input, tool: "AskUserQuestion", callID: "toolu_q"))
        return TimelinePage(session: a, items: [item], start: 0, end: 100, hasMore: false, reset: false)
    }

    func testAnswerBuildsLabelledSelectionsFromTheDerivedPrompt() {
        let t = FakeTransport()
        _ = runner("answer", "alpha", "[[1]]", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(activity: "waiting"), reason: .initial))
        guard case .req(let cid, .timeline(a, .latest, 200, nil)) = t.sent.last else { return XCTFail("\(t.sent)") }
        t.push(.page(cid: cid, questionPage()))
        guard case .cmd(_, .answerPrompt(a, _, "toolu_q", let answer, _, _)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(answer, .answers([[AnswerSelection(index: 1, label: "Blue")]]))
    }

    /// A codex native approval is never a transcript record; the Mac sends its words on the
    /// session (`WireSession.openPrompt`), and the CLI has to read them there, as the phone does.
    private func codexFleet(call: String) -> FleetSnapshot {
        let open = WireOpenPrompt(callID: "codex-native:s:t:NTE=", kind: "permission",
                                  tool: "Bash", summary: "git rebase master")
        return FleetSnapshot(projects: [
            WireProject(id: project, name: "a", path: "/w/a", sessions: [
                WireSession(id: a, title: "alpha", agent: "codex", activity: "waiting",
                            openPromptCall: .call(call), openPrompt: open),
            ]),
        ])
    }

    func testPromptReadsTheOfferedDialogANativeCodexApprovalArrivesAs() {
        let t = FakeTransport()
        _ = runner("prompt", "alpha", transport: t)
        t.push(.snapshot(seq: 1, fleet: codexFleet(call: "codex-native:s:t:NTE="), reason: .initial))
        guard case .req(let cid, _) = t.sent.last else { return XCTFail() }
        t.push(.page(cid: cid, TimelinePage(session: a, items: [], start: 0, end: 0, hasMore: false, reset: false)))
        XCTAssertTrue(out.joined().contains("codex-native:s:t:NTE="), "\(out) \(err)")
        XCTAssertTrue(out.joined().contains("git rebase master"), "\(out)")
    }

    /// A grok tab on its folder-trust screen: the Mac read the dialog off the screen, and the tab
    /// has no session file yet, so a timeline fetch would answer "unreadable" and end the command.
    private func trustFleet() -> FleetSnapshot {
        let call = ScreenPromptID.menu(prompt: "Trust /w/a?", labels: ["Yes, proceed", "No, quit"])
        let questions = [PromptQuestion(question: "Trust /w/a?", options: [
            PromptQuestion.Option(label: "Yes, proceed"), PromptQuestion.Option(label: "No, quit"),
        ])]
        return FleetSnapshot(projects: [
            WireProject(id: project, name: "a", path: "/w/a", sessions: [
                WireSession(id: a, title: "alpha", agent: "grok", activity: "waiting",
                            openPromptCall: .call(call),
                            openPrompt: WireOpenPrompt(callID: call, kind: "question", questions: questions)),
            ]),
        ])
    }

    func testPromptShowsAScreenDialogWithoutFetchingATimeline() {
        let t = FakeTransport()
        _ = runner("prompt", "alpha", transport: t)
        t.push(.snapshot(seq: 1, fleet: trustFleet(), reason: .initial))
        XCTAssertTrue(t.sent.isEmpty, "no timeline request: \(t.sent)")
        XCTAssertEqual(code, 0, "\(err)")
        XCTAssertTrue(out.joined().contains("Yes, proceed"), "\(out)")
    }

    func testAnswerToAScreenDialogGoesStraightToTheMac() {
        let t = FakeTransport()
        _ = runner("answer", "alpha", "[[0]]", transport: t)
        t.push(.snapshot(seq: 1, fleet: trustFleet(), reason: .initial))
        guard case .cmd(_, .answerPrompt(a, _, _, let answer, _, _)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(answer, .answers([[AnswerSelection(index: 0, label: "Yes, proceed")]]))
    }

    func testPromptIgnoresAnOfferTheMacNoLongerNames() {
        let t = FakeTransport()
        _ = runner("prompt", "alpha", transport: t)
        t.push(.snapshot(seq: 1, fleet: codexFleet(call: "codex-native:s:t:other"), reason: .initial))
        guard case .req(let cid, _) = t.sent.last else { return XCTFail() }
        t.push(.page(cid: cid, TimelinePage(session: a, items: [], start: 0, end: 0, hasMore: false, reset: false)))
        XCTAssertTrue(err.joined().contains("no_prompt"), "\(err)")
    }

    /// **A subagent's dialog, "Skills" (2026-11-02).** The Mac named the call and the
    /// subagent (`openPromptAgent`), but the CLI read the parent's page, found nothing open and
    /// said `no_prompt`. It must read that subagent's page, as the phone does, and answer naming
    /// the subagent, which the Mac requires for a subagent's call.
    private func subagentFleet() -> FleetSnapshot {
        FleetSnapshot(projects: [
            WireProject(id: project, name: "a", path: "/w/a", sessions: [
                WireSession(id: a, title: "alpha", agent: "claude", activity: "waiting",
                            openPromptCall: .call("toolu_SUB"), openPromptAgent: "a4007ba5dd16f59f1"),
            ]),
        ])
    }

    private func subagentBashPage() -> TimelinePage {
        let item = TimelineItem(
            id: TimelineItem.identifier(offset: 0, index: 0), kind: .toolCall, status: .complete,
            body: .init(text: #"{"command":"grok -p probe"}"#, tool: "Bash", callID: "toolu_SUB"))
        return TimelinePage(session: a, items: [item], start: 0, end: 100, hasMore: false, reset: false)
    }

    func testPromptReadsASubagentsDialogFromThatSubagentsPage() {
        let t = FakeTransport()
        _ = runner("prompt", "alpha", transport: t)
        t.push(.snapshot(seq: 1, fleet: subagentFleet(), reason: .initial))
        guard case .req(let cid, .timeline(a, .latest, _, .some("a4007ba5dd16f59f1"))) = t.sent.last
        else { return XCTFail("the subagent's page, not the parent's: \(t.sent)") }
        t.push(.page(cid: cid, subagentBashPage()))
        XCTAssertTrue(out.joined().contains("toolu_SUB"), "\(out) \(err)")
    }

    func testAnswerToASubagentsDialogNamesTheSubagent() {
        let t = FakeTransport()
        _ = runner("answer", "alpha", "allow", transport: t)
        t.push(.snapshot(seq: 1, fleet: subagentFleet(), reason: .initial))
        guard case .req(let cid, _) = t.sent.last else { return XCTFail("\(t.sent)") }
        t.push(.page(cid: cid, subagentBashPage()))
        guard case .cmd(_, .answerPrompt(a, _, "toolu_SUB", .allow, .some("a4007ba5dd16f59f1"), _)) = t.sent.last
        else { return XCTFail("\(t.sent) \(err)") }
    }

    func testAnswerOutOfRangeIsExitTwoAndSendsNothing() {
        let t = FakeTransport()
        _ = runner("answer", "alpha", "[[5]]", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(activity: "waiting"), reason: .initial))
        guard case .req(let cid, _) = t.sent.last else { return XCTFail() }
        t.push(.page(cid: cid, questionPage()))
        XCTAssertEqual(code, 2)
        XCTAssertEqual(t.sent.count, 1, "only the timeline request went out")
    }

    func testRawCorrelatesItsReply() {
        let t = FakeTransport()
        _ = runner("raw", #"{"t":"req","cid":99,"op":"session.recentlyClosed"}"#, transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        XCTAssertEqual(t.sent.last, .req(cid: 99, .recentlyClosed))
        t.push(.ack(cid: 1))                      // someone else's
        XCTAssertNil(code)
        t.push(.recentlyClosed(cid: 99, []))
        XCTAssertEqual(code, 0)
    }

    // MARK: Behaviour beyond the brief's table

    /// A caught-up resume is answered with an empty replay, so a quiet fleet sends no frame at
    /// all. Reachability has to come from `onReady`, or an app restart ends `tail` with 69.
    func testTailSinceSurvivesARestartWhenNothingWasReplayed() {
        let t = FakeTransport()
        _ = runner("tail", "--since", "6", transport: t)
        t.ready()
        t.onDisconnect?(nil)
        XCTAssertNil(code, "tail never finishes on its own")
        XCTAssertEqual(scheduled.count, 1)
        guard let reconnect = scheduled.first else { return } // not a crash that ends the suite
        reconnect.1()
        XCTAssertEqual(t.connects, [6, 6])
    }

    func testRawParseErrorIsTwoAndNeverConnects() {
        let t = FakeTransport()
        _ = runner("raw", "not json", transport: t)
        XCTAssertEqual(code, 2)
        XCTAssertTrue(t.connects.isEmpty)
    }

    func testTailSinceWithATitleIsTwo() {
        let t = FakeTransport()
        _ = runner("tail", "--session", "alpha", "--since", "3", transport: t)
        XCTAssertEqual(code, 2)
        XCTAssertTrue(t.connects.isEmpty)
    }

    func testDisconnectAfterAFrameIsOneForACommand() {
        let t = FakeTransport()
        _ = runner("close", "alpha", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        t.onDisconnect?(nil)
        XCTAssertEqual(code, 1)
        XCTAssertTrue(err.joined().contains("disconnected"))
    }

    func testWaitTimeoutIsOne() {
        let t = FakeTransport()
        _ = runner("wait", "alpha", "--for", "idle", "--timeout", "5", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(activity: "busy"), reason: .initial))
        XCTAssertNil(code)
        XCTAssertEqual(scheduled.map(\.0), [5])
        scheduled[0].1()
        XCTAssertEqual(code, 1)
        XCTAssertTrue(err.joined().contains("timed_out"))
    }

    func testWaitForAnActivityOnARemovedSessionIsGone() {
        let t = FakeTransport()
        _ = runner("wait", "alpha", "--for", "idle", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(activity: "busy"), reason: .initial))
        t.push(.event(seq: 2, .sessionRemoved(id: a)))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(err.joined().contains("gone"))
    }

    func testNewTimeoutIsLaunchUnconfirmed() {
        let t = FakeTransport()
        _ = runner("new", "/w/a", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .cmd(let cid, _) = t.sent.last else { return XCTFail() }
        t.push(.ack(cid: cid))
        XCTAssertEqual(scheduled.map(\.0), [30])
        scheduled[0].1()
        XCTAssertEqual(code, 1)
        XCTAssertTrue(err.joined().contains("launch_unconfirmed"))
    }

    /// The replicator can emit the event while the command is still being applied, before the
    /// ack is written, so the two are accepted in either order.
    func testNewAcceptsTheSessionAddedBeforeTheAck() {
        let t = FakeTransport()
        _ = runner("new", "/w/a", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .cmd(let cid, _) = t.sent.last else { return XCTFail() }
        let ours = WireSession(id: UUID(), title: "new", agent: "claude")
        t.push(.event(seq: 2, .sessionAdded(ours, project: project, at: 1)))
        XCTAssertNil(code, "not done until the Mac acks")
        t.push(.ack(cid: cid))
        XCTAssertEqual(code, 0)
        XCTAssertTrue(out.joined().contains(ours.id.uuidString))
    }

    func testAnswerCountMismatchIsTwoAndSendsNothing() {
        let t = FakeTransport()
        _ = runner("answer", "alpha", "[[1],[0]]", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(activity: "waiting"), reason: .initial))
        guard case .req(let cid, _) = t.sent.last else { return XCTFail() }
        t.push(.page(cid: cid, questionPage()))
        XCTAssertEqual(code, 2)
        XCTAssertEqual(t.sent.count, 1, "only the timeline request went out")
    }

    func testAllowAgainstAQuestionIsTwo() {
        let t = FakeTransport()
        _ = runner("answer", "alpha", "allow", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(activity: "waiting"), reason: .initial))
        guard case .req(let cid, _) = t.sent.last else { return XCTFail() }
        t.push(.page(cid: cid, questionPage()))
        XCTAssertEqual(code, 2)
        XCTAssertEqual(t.sent.count, 1, "only the timeline request went out")
    }

    func testPlanWithNoGateIsOne() {
        let t = FakeTransport()
        _ = runner("plan", "approve", "alpha", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(err.joined().contains("no_plan_gate"))
        XCTAssertTrue(t.sent.isEmpty)
    }

    func testTimelinePrintsThePage() {
        let t = FakeTransport()
        _ = runner("timeline", "alpha", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .req(let cid, .timeline(a, .latest, 40, nil)) = t.sent.last else { return XCTFail("\(t.sent)") }
        let page = questionPage()
        t.push(.page(cid: cid, page))
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, [CLIOutput.json(page)])
    }

    func testOpenPrintsTheSessionID() {
        let t = FakeTransport()
        _ = runner("open", "conv-1", "--project", "/w/a", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .req(let cid, .openConversation("conv-1", "/w/a", false)) = t.sent.last else { return XCTFail("\(t.sent)") }
        let opened = UUID()
        t.push(.session(cid: cid, opened))
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, [opened.uuidString])
    }

    /// An already-open conversation selects its tab wherever it is filed. That tab's id alone
    /// reads as "opened in /w/b" when it is in /w/a: the DuckDB agent took it that way.
    func testOpenSaysWhenTheConversationIsAlreadyOpenInAnotherProject() {
        let t = FakeTransport()
        _ = runner("open", "conv-1", "--project", "/w/b", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .req(let cid, .openConversation) = t.sent.last else { return XCTFail("\(t.sent)") }
        t.push(.session(cid: cid, a))
        XCTAssertEqual(code, 0, "still opened, so still success")
        XCTAssertEqual(out, [a.uuidString])
        XCTAssertTrue(err.joined().contains("already open in a (/w/a)"), err.joined())
        XCTAssertTrue(err.joined().contains("flightdeck move \(a.uuidString) /w/b"), err.joined())
    }

    func testOpenIntoTheTabsOwnProjectSaysNothing() {
        let t = FakeTransport()
        _ = runner("open", "conv-1", "--project", "/w/a", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .req(let cid, _) = t.sent.last else { return XCTFail() }
        t.push(.session(cid: cid, a))
        XCTAssertEqual(err, [])
    }

    func testMoveSendsTheOpenProjectsPath() {
        let t = FakeTransport()
        _ = runner("move", "alpha", "b", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .req(let cid, .sessionMove(a, "/w/b")) = t.sent.last else { return XCTFail("\(t.sent)") }
        let result = WireProjectMoveResult(ok: true, message: "Moving.", to: "/w/b")
        t.push(.projectMoved(cid: cid, result))
        XCTAssertEqual(code, 0)
    }

    func testMoveToADirectoryNoProjectNamesSendsItsPath() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-move-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = FakeTransport()
        _ = runner("move", "alpha", dir.path, transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .req(_, .sessionMove(a, let path)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(path, dir.standardizedFileURL.path)
    }

    func testMoveToNothingIsAUsageError() {
        let t = FakeTransport()
        _ = runner("move", "alpha", "/no/such/fd-place", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        XCTAssertEqual(code, 2)
        XCTAssertTrue(err.joined().contains("no project or directory"), err.joined())
    }

    func testARefusedMoveIsExitOneWithItsMessage() {
        let t = FakeTransport()
        _ = runner("move", "alpha", "b", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .req(let cid, _) = t.sent.last else { return XCTFail() }
        t.push(.projectMoved(cid: cid, WireProjectMoveResult(ok: false, message: "Only claude conversations can move.")))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(err.joined().contains("Only claude"), err.joined())
    }
    // MARK: Final-review fixes

    private func activityChanged(_ seq: Int, _ value: String) -> ServerFrame {
        .event(seq: seq, .activityChanged(id: a, activity: value, waitingFor: nil,
                                          subagentCount: 0, hasBackgroundWork: false))
    }

    private func options(_ cid: Int) -> ServerFrame {
        .newSessionOptions(cid: cid, WireNewSessionOptions(project: project, options: [
            WireNewSessionOption(agent: "claude", agentName: "Claude", index: 0, accountName: nil, isDefault: true),
            WireNewSessionOption(agent: "codex", agentName: "Codex", index: 0, accountName: "work", isDefault: true),
            WireNewSessionOption(agent: "codex", agentName: "Codex", index: 1, accountName: "home", isDefault: false),
        ]))
    }

    /// `--agent` alone is account 0, and it is checked against the project's real menu before
    /// anything is asked for: FleetService reads a row it cannot match as a plain `+`.
    func testNewWithAnAgentChecksTheOptionsThenSendsAccountZero() {
        let t = FakeTransport()
        _ = runner("new", "/w/a", "--agent", "codex", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .req(let cid, .newSessionOptions(project)) = t.sent.last else { return XCTFail("\(t.sent)") }
        t.push(options(cid))
        guard case .cmd(_, .newSession(project, "codex", 0, nil, nil, nil, nil)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertNil(code)
    }

    /// Runs `new /w/a --worktree job` (with `--base origin/main` when asked) and returns the cid
    /// of the `session.new` it sent, having checked what the command carried.
    private func sentWorktreeNew(base: Bool = false, t: FakeTransport) -> Int? {
        _ = base ? runner("new", "/w/a", "--worktree", "job", "--base", "origin/main", transport: t)
                 : runner("new", "/w/a", "--worktree", "job", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .cmd(let cid, .newSession(project, nil, nil, nil, nil, "job", let sentBase)) = t.sent.last else {
            XCTFail("\(t.sent)"); return nil
        }
        XCTAssertEqual(sentBase, base ? "origin/main" : nil)
        return cid
    }

    func testNewWithAWorktreeSendsItAndPrintsThePathNextToTheID() throws {
        let t = FakeTransport()
        let cid = try XCTUnwrap(sentWorktreeNew(base: true, t: t))
        let ours = WireSession(id: UUID(), title: "new", agent: "claude")
        t.push(.event(seq: 2, .sessionAdded(ours, project: project, at: 1)))
        t.push(.sessionWorktree(cid: cid, ours.id, path: "/w/a/.claude/worktrees/job"))
        XCTAssertEqual(code, 0)
        let row = try JSONSerialization.jsonObject(with: Data(out.joined().utf8)) as? [String: Any]
        XCTAssertEqual(row?["id"] as? String, ours.id.uuidString)
        XCTAssertEqual(row?["worktree"] as? String, "/w/a/.claude/worktrees/job")
    }

    /// An older Mac ignores the key and opens the tab in the project; exiting 0 would say it worked.
    func testNewWithAWorktreeAgainstAnOlderMacFails() throws {
        let t = FakeTransport()
        let cid = try XCTUnwrap(sentWorktreeNew(t: t))
        t.push(.session(cid: cid, UUID()))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(err.joined().contains("predates --worktree"), err.joined())
    }

    func testAWorktreeRefusalTheCallerCanFixIsTwoButAGitFailureIsOne() throws {
        for (refusal, expected) in [("worktree_branch_exists", Int32(2)), ("worktree_not_repo", 2),
                                    ("worktree_unknown_base", 2), ("worktree_failed", 1)] {
            code = nil; err = []
            let t = FakeTransport()
            let cid = try XCTUnwrap(sentWorktreeNew(t: t))
            t.push(.err(cid: cid, code: refusal, message: "why"))
            XCTAssertEqual(code, expected, refusal)
            XCTAssertTrue(err.joined().contains("why"), refusal)
        }
    }

    func testNewWithNoMatchingAgentAccountIsTwoAndNeverAsks() {
        let t = FakeTransport()
        _ = runner("new", "/w/a", "--agent", "codex", "--account", "3", transport: t)
        t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
        guard case .req(let cid, .newSessionOptions) = t.sent.last else { return XCTFail("\(t.sent)") }
        t.push(options(cid))
        XCTAssertEqual(code, 2)
        XCTAssertEqual(t.sent.count, 1, "no session.new went out")
        let message = err.joined(separator: "\n")
        XCTAssertTrue(message.contains("no such agent/account for this project"), message)
        XCTAssertTrue(message.contains("codex 1"), "the available rows are listed: \(message)")
    }

    // `send --wait`: the tab is still idle when the send is acked, so a bare `wait` after
    // `send` returns at once. These pin the three-step gate that replaces it.

    private func sendWait(_ extra: String..., t: FakeTransport) -> UUID? {
        let args = ["send", "self", "hi", "--wait"] + extra
        let invocation: CLIInvocation
        do { invocation = try CLIArguments.parse(args) } catch {
            XCTFail("parse: \(error)"); return nil
        }
        let r = CLIRunner(invocation: invocation, transport: t,
                          context: CLIContext(selfID: a, cwd: "/w/a", json: true, isTTY: false),
                          out: { self.out.append($0) }, err: { self.err.append($0) },
                          finish: { self.code = $0 }, schedule: { self.scheduled.append(($0, $1)) })
        r.run()
        t.push(.snapshot(seq: 1, fleet: fleet(activity: "idle"), reason: .initial))
        guard case .cmd(let cid, .prompt(a, let token, "hi", _)) = t.sent.last else {
            XCTFail("\(t.sent)"); return nil
        }
        t.push(.ack(cid: cid))
        XCTAssertNil(code, "the ack is not the turn")
        return token
    }

    func testSendWaitFinishesWhenTheTurnItStartedEnds() {
        let t = FakeTransport()
        guard let token = sendWait(t: t) else { return }
        t.push(.event(seq: 2, .promptTyped(id: a, token: token)))
        t.push(activityChanged(3, "busy"))
        XCTAssertNil(code)
        t.push(activityChanged(4, "idle"))
        XCTAssertEqual(code, 0)
        XCTAssertTrue(out.last?.contains(a.uuidString) == true, "\(out)")
    }

    func testSendWaitIgnoresActivityBeforeItsPromptIsTyped() {
        let t = FakeTransport()
        guard let token = sendWait(t: t) else { return }
        t.push(activityChanged(2, "busy"))
        t.push(activityChanged(3, "idle"))
        XCTAssertNil(code, "nothing counts before our text is typed")
        t.push(.event(seq: 4, .promptTyped(id: a, token: UUID())))
        t.push(activityChanged(5, "busy"))
        t.push(activityChanged(6, "idle"))
        XCTAssertNil(code, "someone else's prompt being typed is not ours")
        t.push(.event(seq: 7, .promptTyped(id: a, token: token)))
        t.push(activityChanged(8, "busy"))
        t.push(activityChanged(9, "waiting"))
        XCTAssertEqual(code, 0)
    }

    func testSendWaitIgnoresAnIdleBeforeAnyBusy() {
        let t = FakeTransport()
        guard let token = sendWait(t: t) else { return }
        t.push(.event(seq: 2, .promptTyped(id: a, token: token)))
        t.push(activityChanged(3, "idle"))
        XCTAssertNil(code, "an idle before the turn started is the old state")
        t.push(activityChanged(4, "busy"))
        t.push(activityChanged(5, "idle"))
        XCTAssertEqual(code, 0)
    }

    func testSendWaitPromptExpiredIsOne() {
        let t = FakeTransport()
        guard let token = sendWait(t: t) else { return }
        t.push(.event(seq: 2, .promptExpired(id: a, token: UUID())))
        XCTAssertNil(code, "another prompt's expiry is not ours")
        t.push(.event(seq: 3, .promptExpired(id: a, token: token)))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(err.joined().contains("prompt_expired"))
    }

    func testSendWaitGoneIsOne() {
        let t = FakeTransport()
        guard sendWait(t: t) != nil else { return }
        t.push(.event(seq: 2, .sessionRemoved(id: a)))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(err.joined().contains("gone"))
    }

    func testSendWaitTimeoutIsOne() {
        let t = FakeTransport()
        guard sendWait("--timeout", "5", t: t) != nil else { return }
        XCTAssertEqual(scheduled.map(\.0), [5])
        scheduled.first?.1()
        XCTAssertEqual(code, 1)
        XCTAssertTrue(err.joined().contains("timed_out"))
    }

    /// `wait` outlives an app restart the way `tail` does: it resumes from its last seq and
    /// still sees the change it is waiting on.
    func testWaitReconnectsAndResumesFromLastSeq() {
        let t = FakeTransport()
        _ = runner("wait", "alpha", "--for", "idle", transport: t)
        t.push(.snapshot(seq: 5, fleet: fleet(activity: "busy"), reason: .initial))
        t.push(.event(seq: 6, .unreadChanged(id: a, isUnread: true)))
        t.onDisconnect?(nil)
        XCTAssertNil(code, "a restart is not the end of a wait")
        XCTAssertEqual(scheduled.count, 1)
        guard let reconnect = scheduled.first else { return }
        reconnect.1()
        XCTAssertEqual(t.connects, [0, 6])
        t.push(activityChanged(7, "idle"))
        XCTAssertEqual(code, 0)
    }

    // The spec: a pipe gets JSON. `prompt` and `new` followed only `--json`.

    func testPromptPrintsJSONToAPipeAndTextToATerminal() {
        for (isTTY, expectJSON) in [(false, true), (true, false)] {
            out = []
            let t = FakeTransport()
            _ = runner("prompt", "alpha", transport: t, json: false, isTTY: isTTY)
            t.push(.snapshot(seq: 1, fleet: fleet(activity: "waiting"), reason: .initial))
            guard case .req(let cid, _) = t.sent.last else { return XCTFail() }
            t.push(.page(cid: cid, questionPage()))
            XCTAssertEqual(out.first?.hasPrefix("{"), expectJSON, "isTTY \(isTTY): \(out)")
        }
    }

    func testNewPrintsJSONToAPipeAndTheIDToATerminal() {
        for (isTTY, expectJSON) in [(false, true), (true, false)] {
            out = []
            let t = FakeTransport()
            _ = runner("new", "/w/a", transport: t, json: false, isTTY: isTTY)
            t.push(.snapshot(seq: 1, fleet: fleet(), reason: .initial))
            guard case .cmd(let cid, _) = t.sent.last else { return XCTFail() }
            let ours = WireSession(id: UUID(), title: "new", agent: "claude")
            t.push(.event(seq: 2, .sessionAdded(ours, project: project, at: 1)))
            t.push(.ack(cid: cid))
            XCTAssertEqual(out, [expectJSON ? CLIOutput.json(ours) : ours.id.uuidString], "isTTY \(isTTY)")
        }
    }

    /// Found live: `intake tasks` printed its answer and then never exited, because its own reply
    /// handler skipped the `finish(0)` that `request` ends with.
    func testIntakeTasksFinishesAfterPrintingItsAnswer() {
        let t = FakeTransport()
        let intake = UUID()
        _ = runner("intake", "tasks", String(intake.uuidString.prefix(6)), transport: t)
        t.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: [
            WireProject(id: project, name: "a", path: "/w/a", intakes: [
                WireIntakeSummary(id: intake, title: "Plan", state: "released", needsAttention: false, now: "Review",
                                  releasedTaskCount: 1, createdAt: Date(timeIntervalSince1970: 0)),
            ]),
        ]), reason: .initial))
        guard case .req(let cid, .intakeTasks(intake, false)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertNil(code)
        let review = WireReleaseReview(state: "released", summary: "", canRelease: false, releaseButton: "",
                                       confirmation: "", tasks: [])
        t.push(.intakeTasks(cid: cid, WireIntakeTasks(review: review, liveStatus: "fresh")))
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(code, 0)
    }
}
