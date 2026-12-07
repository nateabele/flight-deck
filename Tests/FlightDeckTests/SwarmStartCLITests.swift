import FleetKit
import XCTest

/// `flightdeck swarm start|stop|options`: parsing, what each verb sends, and what a refusal says.
final class SwarmStartCLITests: XCTestCase {
    private let project = UUID()
    private let intake = UUID()

    private func parse(_ args: String...) throws -> CLIInvocation { try CLIArguments.parse(args) }

    func testAPlainStartLeavesEveryOptionToTheSheet() throws {
        XCTAssertEqual(try parse("swarm", "start", "app").command,
                       .swarm(.start(project: "app", intake: nil, cap: nil, poolCaps: nil, token: nil)))
    }

    func testStartTakesTheSheetsOptions() throws {
        let token = UUID()
        let parsed = try parse("swarm", "start", "app", "--cap", "4", "--pool-cap", "pool-a=2", "--pool-cap", "pool-b=1",
                               "--intake", "Ship it", "--token", token.uuidString, "--json")
        XCTAssertEqual(parsed.command, .swarm(.start(project: "app", intake: "Ship it", cap: 4,
                                                     poolCaps: ["pool-a": 2, "pool-b": 1], token: token)))
        XCTAssertTrue(parsed.json)
    }

    func testCapAutoIsTheDefaultSpelledOut() throws {
        XCTAssertEqual(try parse("swarm", "start", "app", "--cap", "auto").command,
                       try parse("swarm", "start", "app").command, "no cap on the wire is auto")
        XCTAssertEqual(try parse("swarm", "start", "app", "--cap", "AUTO", "--intake", "x").command,
                       .swarm(.start(project: "app", intake: "x", cap: nil, poolCaps: nil, token: nil)))
        XCTAssertEqual(try parse("swarm", "start", "app", "--cap", "auto", "--cap", "4").command,
                       .swarm(.start(project: "app", intake: nil, cap: 4, poolCaps: nil, token: nil)), "the last one wins")
    }

    func testStopAndOptionsParse() throws {
        XCTAssertEqual(try parse("swarm", "stop", "app").command, .swarm(.stop(project: "app")))
        XCTAssertEqual(try parse("swarm", "options", "app").command, .swarm(.options(project: "app", intake: nil)))
        XCTAssertEqual(try parse("swarm", "options", "app", "--intake", "3f2a").command,
                       .swarm(.options(project: "app", intake: "3f2a")))
        XCTAssertEqual(try parse("swarm", "pause", "app").command, .swarmControl(project: "app", pause: true))
        XCTAssertEqual(try parse("swarm", "resume", "app").command, .swarmControl(project: "app", pause: false))
    }

    func testMalformedOptionsAreUsageErrors() {
        XCTAssertThrowsError(try parse("swarm"))
        XCTAssertThrowsError(try parse("swarm", "start"))
        XCTAssertThrowsError(try parse("swarm", "start", "app", "--cap", "many"))
        XCTAssertThrowsError(try parse("swarm", "start", "app", "--cap"))
        XCTAssertThrowsError(try parse("swarm", "start", "app", "--pool-cap", "pool-a"))
        XCTAssertThrowsError(try parse("swarm", "start", "app", "--pool-cap", "=2"))
        XCTAssertThrowsError(try parse("swarm", "start", "app", "--token", "nope"))
        XCTAssertThrowsError(try parse("swarm", "start", "app", "--model", "opus"), "the sheet has no model option")
        XCTAssertThrowsError(try parse("swarm", "pause"))
        XCTAssertThrowsError(try parse("swarm", "pause", "app", "extra"))
        XCTAssertThrowsError(try parse("swarm", "stop", "app", "extra"))
        XCTAssertThrowsError(try parse("swarm", "stop", "app", "--cap", "2"))
        XCTAssertThrowsError(try parse("swarm", "juggle", "app"))
    }

    func testTheWireCarriesAFreshTokenUnlessOneWasGiven() {
        let command = SwarmStartCommand.start(project: "app", intake: "ship", cap: 2, poolCaps: ["p": 1], token: nil)
        let minted = UUID()
        XCTAssertEqual(command.wire(project: project, intake: intake, mint: { minted }),
                       .command(.swarmStart(project: project, token: minted, intake: intake, cap: 2, poolCaps: ["p": 1])))
        let given = UUID()
        XCTAssertEqual(SwarmStartCommand.start(project: "app", intake: nil, cap: nil, poolCaps: nil, token: given).wire(project: project, intake: nil),
                       .command(.swarmStart(project: project, token: given, intake: nil, cap: nil, poolCaps: nil)))
        XCTAssertNotEqual(command.wire(project: project, intake: intake), command.wire(project: project, intake: intake), "each invocation mints its own")
        XCTAssertEqual(SwarmStartCommand.stop(project: "app").wire(project: project, intake: nil), .command(.swarmStop(project: project)))
        XCTAssertEqual(SwarmStartCommand.options(project: "app", intake: nil).wire(project: project, intake: nil),
                       .request(.swarmOptions(project: project, intake: nil)))
    }

    func testEveryRefusalCodeHasASentence() {
        for code in ["unknown_project", "no_flight_control", "unknown_intake", "not_released", "bad_option", "already_running",
                     "not_ready", "tasks_unreadable", "no_tasks", "launch_failed", "no_swarm", "out_of_scope"] {
            XCTAssertTrue(IntakeRefusal.codes.contains(code), code)
            XCTAssertTrue(IntakeRefusal.sentence(code: code, message: nil).hasSuffix("."), code)
        }
    }

    func testOptionsPrintTheSheetsOwnOrder() {
        let options = WireSwarmOptions(
            defaultCap: 3, minCap: 1, maxCap: 16, poolCaps: ["pool-a": 2],
            agents: [WireLaunchAgent(agent: "claude", models: ["opus", "sonnet"], defaultModel: "opus")],
            pools: [WireLaunchPool(id: "pool-a", label: "Team", agent: "claude"), WireLaunchPool(id: "pool-b", label: "Solo", agent: "codex")],
            tasks: [WireLaunchTask(id: "fx-1", title: "One", routing: "claude · opus · pool-a", unroutable: nil),
                    WireLaunchTask(id: "fx-2", title: "Two", routing: nil, unroutable: "no execution block")],
            existing: "paused")
        XCTAssertEqual(SwarmStartOutput.options(options), """
        agents at once: default 3 (1 to 16)
        existing swarm: paused (start refuses until it is stopped)
        pools (--pool-cap POOL=N):
          pool-a  Team  [claude]  default cap 2
          pool-b  Solo  [codex]  no default cap
        agents:
          claude: opus, sonnet (default opus)
        tasks: 1 of 2 can run
          fx-1  One  claude · opus · pool-a
          fx-2  Two  unroutable: no execution block
        """)
    }

    func testOptionsPrintAutoAsTheDefaultWithItsNumber() {
        let options = WireSwarmOptions(defaultCap: 9, minCap: 1, maxCap: 16, poolCaps: [:], agents: [], pools: [], tasks: [],
                                       autoCap: true)
        XCTAssertTrue(SwarmStartOutput.options(options).hasPrefix("agents at once: default auto (9) (1 to 16)"),
                      SwarmStartOutput.options(options))
    }

    func testHelpNamesTheThreeVerbs() {
        for verb in ["swarm start", "swarm stop", "swarm options"] {
            XCTAssertEqual(CLIHelp.topic(for: verb.split(separator: " ").map(String.init)), verb)
        }
        XCTAssertEqual(CLIHelp.topic(for: ["swarm"]), "swarm")
    }
}

/// The runner end of the verbs, against a fake socket.
final class SwarmStartRunnerTests: XCTestCase {
    private let project = UUID()
    private var out: [String] = []
    private var err: [String] = []
    private var code: Int32?

    private func run(_ args: String..., transport: FakeTransport, json: Bool = false) {
        let invocation = try! CLIArguments.parse(args)
        CLIRunner(invocation: invocation, transport: transport,
                  context: CLIContext(selfID: nil, cwd: "/w/a", json: json, isTTY: true),
                  out: { self.out.append($0) }, err: { self.err.append($0) },
                  finish: { self.code = $0 }, schedule: { _, _ in }).run()
        transport.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: [WireProject(id: project, name: "app", path: "/w/a")]), reason: .initial))
    }

    func testStartSendsOneCommandAndExitsZeroOnAck() {
        let t = FakeTransport()
        run("swarm", "start", "app", "--cap", "5", transport: t)
        guard case .cmd(let cid, .swarmStart(project, _, nil, 5, nil)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertNil(code, "exit waits for the Mac's answer")
        t.push(.ack(cid: cid))
        XCTAssertEqual(code, 0)
    }

    func testAnIntakeIsNamedByTitleOrPrefixLikeEveryFlightControlVerb() {
        let intake = UUID()
        let summary = WireIntakeSummary(id: intake, title: "Ship it", state: "released", needsAttention: false, createdAt: Date(timeIntervalSince1970: 0))
        for name in ["Ship it", String(intake.uuidString.prefix(6))] {
            let t = FakeTransport()
            let invocation = try! CLIArguments.parse(["swarm", "start", "app", "--intake", name])
            CLIRunner(invocation: invocation, transport: t, context: CLIContext(selfID: nil, cwd: "/w/a", json: false, isTTY: true),
                      out: { _ in }, err: { _ in }, finish: { _ in }, schedule: { _, _ in }).run()
            t.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: [WireProject(id: project, name: "app", path: "/w/a", intakes: [summary])]), reason: .initial))
            guard case .cmd(_, .swarmStart(project, _, intake, nil, nil)) = t.sent.last else { return XCTFail("\(name): \(t.sent)") }
        }
    }

    func testARefusalIsOneSentenceAndExitOne() {
        let t = FakeTransport()
        run("swarm", "start", "app", transport: t)
        guard case .cmd(let cid, _) = t.sent.last else { return XCTFail() }
        t.push(.err(cid: cid, code: "already_running"))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["flightdeck: " + (IntakeRefusal.sentence(code: "already_running", message: nil))])
    }

    func testJSONGetsTheBareCode() {
        let t = FakeTransport()
        run("swarm", "start", "app", "--json", transport: t, json: true)
        guard case .cmd(let cid, _) = t.sent.last else { return XCTFail() }
        t.push(.err(cid: cid, code: "no_tasks"))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["no_tasks"])
    }

    func testOptionsPrintAndStopAcks() {
        let t = FakeTransport()
        run("swarm", "options", "app", transport: t)
        guard case .req(let cid, .swarmOptions(project, nil)) = t.sent.last else { return XCTFail("\(t.sent)") }
        t.push(.swarmOptions(cid: cid, WireSwarmOptions(defaultCap: 3, minCap: 1, maxCap: 16, poolCaps: [:], agents: [], pools: [], tasks: [])))
        XCTAssertEqual(code, 0)
        XCTAssertTrue(out.joined().hasPrefix("agents at once: default 3 (1 to 16)"))

        code = nil
        let s = FakeTransport()
        run("swarm", "stop", "app", transport: s)
        guard case .cmd(let stopCid, .swarmStop(project, nil)) = s.sent.last else { return XCTFail("\(s.sent)") }
        s.push(.ack(cid: stopCid))
        XCTAssertEqual(code, 0)
    }
}
