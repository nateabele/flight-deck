import FleetKit
import XCTest
@testable import FlightDeck

/// `flightdeck landing`: parsing, what each verb sends, what it prints and how it exits.
@MainActor
final class LandingCLITests: XCTestCase {
    private var out: [String] = []
    private var err: [String] = []
    private var code: Int32?

    private let project = UUID()
    private let intake = UUID(uuidString: "3F2A9C1E-0000-4000-8000-000000000001")!
    private let other = UUID(uuidString: "77777777-0000-4000-8000-000000000002")!

    private func parse(_ args: String..., input: CLIInputs.MessageSource = .live) throws -> CLICommand {
        try CLIArguments.parse(["landing"] + args, input: input).command
    }

    private func snapshot() -> FleetSnapshot {
        let created = Date(timeIntervalSince1970: 0)
        let intakes = [WireIntakeSummary(id: intake, title: "Parser", state: "released", needsAttention: false, createdAt: created),
                       WireIntakeSummary(id: other, title: "Docs", state: "released", needsAttention: false, createdAt: created)]
        return FleetSnapshot(projects: [WireProject(id: project, name: "app", path: "/w/app", intakes: intakes)])
    }

    /// A `flightdeck landing …`, past the fleet snapshot.
    private func run(_ args: String..., json: Bool = false, isTTY: Bool = true) throws -> FakeTransport {
        out = []; err = []; code = nil
        let transport = FakeTransport()
        let runner = CLIRunner(invocation: try CLIArguments.parse(["landing"] + args), transport: transport,
                               context: CLIContext(selfID: nil, cwd: "/w/app", json: json, isTTY: isTTY),
                               out: { self.out.append($0) }, err: { self.err.append($0) },
                               finish: { self.code = $0 }, schedule: { _, _ in })
        runner.run()
        transport.ready()
        transport.push(.snapshot(seq: 1, fleet: snapshot(), reason: .initial))
        return transport
    }

    private func asked(_ transport: FakeTransport, line: UInt = #line) -> WireLandingRequest? {
        guard case .req(_, .landing(let request))? = transport.sent.last else { XCTFail("\(transport.sent)", line: line); return nil }
        return request
    }

    private func answer(_ transport: FakeTransport, _ reply: WireLandingReply) {
        guard case .req(let cid, _)? = transport.sent.last else { return XCTFail("\(transport.sent)") }
        transport.push(.landing(cid: cid, reply))
    }

    private func row(_ landing: WireLanding?, log: String? = nil) -> WireLandingRow {
        WireLandingRow(intake: intake, title: "Parser", branch: "fc/parser-3f2a9c1e", worktree: "/w/app.fc/parser-3f2a9c1e",
                       landing: landing, log: log)
    }

    private func landing(_ stage: String, _ line: String, wave: Int? = 2, needsYou: Bool = false) -> WireLanding {
        WireLanding(stage: stage, line: line, wave: wave, since: Date() - 240, needsYou: needsYou)
    }

    // MARK: parsing

    func testEveryFormParses() throws {
        XCTAssertEqual(try parse("status"), .landing(.status(project: nil)))
        XCTAssertEqual(try parse("status", "app"), .landing(.status(project: "app")))
        XCTAssertEqual(try parse("log", "Parser"), .landing(.log(intake: "Parser")))
        XCTAssertEqual(try parse("retry", "3f2a"), .landing(.retry(intake: "3f2a")))
        XCTAssertEqual(try parse("resolved"), .landing(.resolved(intake: nil)))
        XCTAssertEqual(try parse("resolved", "--intake", "Parser"), .landing(.resolved(intake: "Parser")))
        XCTAssertEqual(try parse("blame", "fd-1", "fd-2", "--reason", "it broke the build"),
                       .landing(.blame(tasks: ["fd-1", "fd-2"], reason: "it broke the build", intake: nil)))
        XCTAssertEqual(try parse("file", "--title", "Fix the gate", "--body", "details"),
                       .landing(.file(title: "Fix the gate", body: "details", intake: nil)))
        XCTAssertEqual(try parse("file", "--title", "Fix the gate"), .landing(.file(title: "Fix the gate", body: nil, intake: nil)))
        XCTAssertEqual(try parse("not-ours", "--reason", "the gate was red before"),
                       .landing(.notOurs(reason: "the gate was red before", intake: nil)))
    }

    func testABodyComesFromAFileAsPeerSendDoes() throws {
        let input = CLIInputs.MessageSource(readFile: { _ in "from a file\n" }, readStdin: { "from stdin" })
        XCTAssertEqual(try parse("file", "--title", "T", "--file", "b.md", input: input), .landing(.file(title: "T", body: "from a file", intake: nil)))
        XCTAssertEqual(try parse("file", "--title", "T", "--body", "-", input: input), .landing(.file(title: "T", body: "from stdin", intake: nil)))
        XCTAssertEqual(try parse("not-ours", "--file", "r.md", input: input), .landing(.notOurs(reason: "from a file", intake: nil)))
        XCTAssertThrowsError(try parse("file", "--title", "T", "--body", "x", "--file", "b.md", input: input))
    }

    func testBadFormsAreUsageErrors() {
        XCTAssertThrowsError(try parse())
        XCTAssertThrowsError(try parse("nonsense"))
        XCTAssertThrowsError(try parse("log"))
        XCTAssertThrowsError(try parse("retry"))
        XCTAssertThrowsError(try parse("blame", "--reason", "r"))
        XCTAssertThrowsError(try parse("blame", "fd-1"))
        XCTAssertThrowsError(try parse("file"))
        XCTAssertThrowsError(try parse("file", "--title", ""))
        XCTAssertThrowsError(try parse("not-ours"))
        XCTAssertThrowsError(try parse("status", "--reason", "x"))
    }

    func testTheFourHaveTheirOwnHelpPage() throws {
        for verb in ["resolved", "blame", "file", "not-ours"] {
            XCTAssertEqual(try CLIArguments.parse(["landing", verb, "--help"]).command, .help(topic: "landing integrator"), verb)
        }
        XCTAssertEqual(try CLIArguments.parse(["landing", "status", "--help"]).command, .help(topic: "landing status"))
        XCTAssertEqual(try CLIArguments.parse(["landing", "--help"]).command, .help(topic: "landing"))
    }

    func testTheCLIClaimsLandingStateSoALandingIsNotShownAsExecuting() throws {
        let caps = try CLIArguments.parse(["intake", "ls"]).command.advertisedCaps
        XCTAssertTrue(caps.contains(FleetCapability.landingState))
        XCTAssertTrue(try CLIArguments.parse(["swarm", "ls"]).command.advertisedCaps.contains(FleetCapability.landingState))
    }

    func testALandingExecutionPrintsAsLanding() {
        let landing = WireIntakeSummary(id: intake, title: "Parser", state: "released", needsAttention: false,
                                        createdAt: Date(timeIntervalSince1970: 0), execution: "landing")
        XCTAssertEqual(landing.statusWord, "Landing")
        XCTAssertEqual(WireIntakeSummary.executionWord("landing"), "Landing")
    }

    // MARK: what is sent

    func testStatusAsksTheAppEvenWhenAnOlderSnapshotIsKnown() throws {
        let t = try run("status")
        XCTAssertEqual(asked(t), WireLandingRequest(op: "status"))
        XCTAssertTrue(out.isEmpty, "nothing is printed before the app answers")
        XCTAssertNil(code)
    }

    func testStatusNamesItsProject() throws {
        let t = try run("status", "app")
        XCTAssertEqual(asked(t), WireLandingRequest(op: "status", project: project.uuidString))
    }

    func testLogAndRetryNameTheResolvedIntake() throws {
        XCTAssertEqual(asked(try run("log", "Parser")), WireLandingRequest(op: "log", intake: intake.uuidString))
        XCTAssertEqual(asked(try run("retry", "7777")), WireLandingRequest(op: "retry", intake: other.uuidString))
    }

    func testAnIntakeThatMatchesNothingExitsTwoAndAsksNothing() throws {
        let t = try run("retry", "Nope")
        XCTAssertEqual(code, 2)
        XCTAssertFalse(t.sent.contains { if case .req(_, .landing) = $0 { return true } else { return false } })
    }

    func testTheIntegratorsFourSendTheirWords() throws {
        XCTAssertEqual(asked(try run("resolved")), WireLandingRequest(op: "resolved"))
        XCTAssertEqual(asked(try run("blame", "fd-1", "fd-2", "--reason", "bad edit")),
                       WireLandingRequest(op: "blame", tasks: ["fd-1", "fd-2"], text: "bad edit"))
        XCTAssertEqual(asked(try run("file", "--title", "Gate is red", "--body", "since Monday")),
                       WireLandingRequest(op: "file", title: "Gate is red", text: "since Monday"))
        XCTAssertEqual(asked(try run("not-ours", "--reason", "red on main")), WireLandingRequest(op: "not-ours", text: "red on main"))
        XCTAssertEqual(asked(try run("resolved", "--intake", "Parser")), WireLandingRequest(op: "resolved", intake: intake.uuidString))
    }

    // MARK: what is printed, per stage

    func testStatusPrintsTheAppsOwnWordsForEveryStage() throws {
        let stages = ["draining", "queued", "merging", "conflict", "testing", "retesting", "testingMain", "triage", "fixing",
                      "waitingForMain", "landed", "halted"]
        for stage in stages {
            let t = try run("status")
            answer(t, WireLandingReply(status: "ok", landings: [row(landing(stage, "Words for \(stage)"))]))
            XCTAssertEqual(code, 0, stage)
            XCTAssertTrue(out.joined(separator: "\n").contains("Words for \(stage)"), stage)
            XCTAssertFalse(out.joined(separator: "\n").contains("  \(stage) "), "the line, not the stage, is the text: \(stage)")
        }
    }

    func testStatusTableText() throws {
        let t = try run("status")
        answer(t, WireLandingReply(status: "ok", landings: [row(landing("testing", "Testing the merge, wave 2", wave: 2))]))
        XCTAssertEqual(out.count, 1)
        let lines = out[0].split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].split(separator: " ", omittingEmptySubsequences: true).map(String.init),
                       ["INTAKE", "BRANCH", "WAVE", "LANDING", "SINCE"])
        XCTAssertTrue(lines[1].hasPrefix("Parser"))
        XCTAssertTrue(lines[1].contains("fc/parser-3f2a9c1e"))
        XCTAssertTrue(lines[1].contains("Testing the merge, wave 2"))
        XCTAssertTrue(lines[1].contains("4m ago"))
    }

    func testAnEmptyLineFallsBackToTheStageAndANewStageIsPrintedAsIs() throws {
        var t = try run("status")
        answer(t, WireLandingReply(status: "ok", landings: [row(landing("conflict", ""))]))
        XCTAssertTrue(out[0].contains("conflict"))
        t = try run("status")
        answer(t, WireLandingReply(status: "ok", landings: [row(landing("somethingNewer", ""))]))
        XCTAssertTrue(out[0].contains("somethingNewer"))
        XCTAssertEqual(code, 0)
    }

    func testALandingThatNeedsYouSaysSo() throws {
        let t = try run("status")
        answer(t, WireLandingReply(status: "ok", landings: [row(landing("halted", "Stopped: the gate failed 3 times", needsYou: true))]))
        XCTAssertTrue(out[0].contains("Stopped: the gate failed 3 times"))
        XCTAssertTrue(out[0].contains("needs you"))
    }

    func testABranchWithNoLandingSaysSo() throws {
        let t = try run("status")
        answer(t, WireLandingReply(status: "ok", landings: [row(nil)]))
        XCTAssertTrue(out[0].contains("no landing"))
    }

    func testStatusWithNothingToShowPrintsTheAppsTextOrAPlainOne() throws {
        var t = try run("status")
        answer(t, WireLandingReply(status: "none"))
        XCTAssertEqual(out, ["No intake has a branch of its own."])
        XCTAssertEqual(code, 0)
        t = try run("status")
        answer(t, WireLandingReply(status: "none", text: "Nothing waits to land in app."))
        XCTAssertEqual(out, ["Nothing waits to land in app."])
    }

    func testStatusIsJSONOnARequestAndOnAPipe() throws {
        let reply = WireLandingReply(status: "ok", landings: [row(landing("queued", "Waiting its turn"))])
        var t = try run("status", json: true)
        answer(t, reply)
        XCTAssertEqual(out, [CLIOutput.json(reply)])
        t = try run("status", isTTY: false)
        answer(t, reply)
        XCTAssertEqual(out, [CLIOutput.json(reply)])
    }

    func testLogPrintsThePathThenTheLastLines() throws {
        var t = try run("log", "Parser")
        answer(t, WireLandingReply(status: "ok", text: "merge ok\ngate: 2 failures", landings: [row(nil, log: "/w/app.fc/_landing.log")]))
        XCTAssertEqual(out, ["/w/app.fc/_landing.log", "merge ok\ngate: 2 failures"])
        XCTAssertEqual(code, 0)
        t = try run("log", "Parser")
        answer(t, WireLandingReply(status: "ok", landings: [row(nil, log: "/w/app.fc/_landing.log")]))
        XCTAssertEqual(out, ["/w/app.fc/_landing.log"])
        t = try run("log", "Parser")
        answer(t, WireLandingReply(status: "ok", landings: [row(nil)]))
        XCTAssertEqual(out, ["No log yet for fc/parser-3f2a9c1e."])
    }

    func testTheOthersPrintTheAppsSentence() throws {
        var t = try run("retry", "Parser")
        answer(t, WireLandingReply(status: "ok", text: "Landing again."))
        XCTAssertEqual(out, ["Landing again."])
        XCTAssertEqual(code, 0)
        t = try run("resolved")
        answer(t, WireLandingReply(status: "ok"))
        XCTAssertEqual(out, ["Done."])
        XCTAssertEqual(code, 0)
    }

    // MARK: exit codes

    func testARefusalExitsOneWithTheAppsWordsOnStderr() throws {
        let t = try run("retry", "Parser")
        answer(t, WireLandingReply(status: "refused", text: "Nothing has stopped, so there is nothing to retry."))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["Nothing has stopped, so there is nothing to retry."])
        XCTAssertTrue(out.isEmpty)
    }

    func testARefusalWithNoWordsStillSaysSomething() throws {
        let t = try run("resolved")
        answer(t, WireLandingReply(status: "refused"))
        XCTAssertEqual(code, 1)
        XCTAssertFalse(err.joined().isEmpty)
    }

    func testNoneIsARefusalForAnythingButStatus() throws {
        let t = try run("retry", "Parser")
        answer(t, WireLandingReply(status: "none", text: "Parser has no branch."))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["Parser has no branch."])
    }

    func testAnErrorFrameExitsOne() throws {
        let t = try run("status")
        guard case .req(let cid, _)? = t.sent.last else { return XCTFail() }
        t.push(.err(cid: cid, code: "out_of_scope", message: nil))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["out_of_scope"])
    }

    func testAnAppWithoutLandingsSaysToUpdate() throws {
        let t = try run("status")
        guard case .req(let cid, _)? = t.sent.last else { return XCTFail() }
        t.push(.err(cid: cid, code: "not_implemented", message: nil))
        XCTAssertEqual(code, 1)
        XCTAssertTrue(err.joined().contains("Update"))
    }

    func testAnAppThatIsNotRunningExits69() throws {
        out = []; err = []; code = nil
        let transport = FakeTransport()
        let runner = CLIRunner(invocation: try CLIArguments.parse(["landing", "status"]), transport: transport,
                               context: CLIContext(selfID: nil, cwd: "/w/app", json: false, isTTY: true),
                               out: { self.out.append($0) }, err: { self.err.append($0) },
                               finish: { self.code = $0 }, schedule: { _, _ in })
        runner.run()
        transport.onDisconnect?(nil)
        XCTAssertEqual(code, 69)
    }

    func testUsageExitsTwo() {
        XCTAssertThrowsError(try parse("blame", "fd-1")) { XCTAssertTrue($0 is CLIUsageError) }
    }

    // MARK: words

    func testNoUserFacingTextSaysLane() throws {
        let t = try run("status")
        answer(t, WireLandingReply(status: "none"))
        let pages = CLIHelp.pages.filter { $0.name.hasPrefix("landing") }
        XCTAssertFalse(pages.isEmpty)
        for page in pages {
            let text = CLIHelp.render(page).lowercased()
            XCTAssertFalse(text.contains("lane"), page.name)
        }
        XCTAssertFalse((out + err).joined().lowercased().contains("lane"))
    }
}
