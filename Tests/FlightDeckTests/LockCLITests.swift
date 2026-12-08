import FleetKit
import IntakeKit
import XCTest

/// `flightdeck lock`: parsing, what each verb sends, what it prints and how it exits.
@MainActor
final class LockCLITests: XCTestCase {
    private var rig: LockRig!
    private var out: [String] = []
    private var err: [String] = []
    private var code: Int32?
    private var scheduled: [(TimeInterval, () -> Void)] = []

    override func setUp() async throws { rig = try LockRig() }
    override func tearDown() async throws { rig.remove() }

    private func parse(_ args: String...) throws -> CLICommand { try CLIArguments.parse(args).command }

    private let project = UUID()

    /// A `flightdeck lock …` in the test repository (or its folder `sub`), past the fleet snapshot.
    private func run(_ args: String..., in sub: String = "", isTTY: Bool = false) throws -> FakeTransport {
        out = []; err = []; code = nil; scheduled = []
        let transport = FakeTransport()
        let runner = CLIRunner(invocation: try CLIArguments.parse(["lock"] + args), transport: transport,
                               context: CLIContext(selfID: nil, cwd: rig.repo.path + (sub.isEmpty ? "" : "/" + sub), json: false, isTTY: isTTY),
                               out: { self.out.append($0) }, err: { self.err.append($0) },
                               finish: { self.code = $0 }, schedule: { self.scheduled.append(($0, $1)) })
        runner.run()
        transport.ready()
        transport.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: [WireProject(id: project, name: "app", path: "/w/app")]), reason: .initial))
        return transport
    }

    private func asked(_ transport: FakeTransport, line: UInt = #line) -> WireLockRequest? {
        guard case .req(_, .lock(let request))? = transport.sent.last else { XCTFail("\(transport.sent)", line: line); return nil }
        return request
    }

    private func answer(_ transport: FakeTransport, _ status: String, _ text: String? = nil, locks: [WireLock] = []) {
        guard case .req(let cid, _)? = transport.sent.last else { return XCTFail("\(transport.sent)") }
        transport.push(.lock(cid: cid, WireLockReply(status: status, text: text, locks: locks)))
    }

    private func lock(_ path: String, agent: String = "BlueFox", task: String? = "fd-1", mode: String = "exclusive",
                      project: String = "/w/app", minutes: Double = 4) -> WireLock {
        WireLock(path: path, agent: agent, task: task, session: UUID(), mode: mode, since: Date() - minutes * 60, project: project)
    }

    /// Runs what was scheduled after `delay`, once.
    private func pass(_ delay: TimeInterval, line: UInt = #line) {
        let due = scheduled.filter { $0.0 == delay }
        XCTAssertFalse(due.isEmpty, "nothing is due in \(delay) s", line: line)
        scheduled.removeAll { $0.0 == delay }
        due.forEach { $0.1() }
    }

    private let heldText = "Flight Deck: a.txt is being edited by BlueFox (task fd-1), who has not committed it yet."

    // MARK: Parsing

    func testEveryFormParses() throws {
        XCTAssertEqual(try parse("lock", "list"), .lock(.list(project: nil)))
        XCTAssertEqual(try parse("lock", "list", "app", "--json"), .lock(.list(project: "app")))
        XCTAssertEqual(try parse("lock", "why", "a.txt"), .lock(.why(path: "a.txt")))
        XCTAssertEqual(try parse("lock", "add", "a.txt", "stack:db"), .lock(.add(paths: ["a.txt", "stack:db"], shared: false)))
        XCTAssertEqual(try parse("lock", "add", "--shared", "src/**"), .lock(.add(paths: ["src/**"], shared: true)))
        XCTAssertEqual(try parse("lock", "release", "a.txt", "b.txt"), .lock(.release(paths: ["a.txt", "b.txt"], all: false)))
        XCTAssertEqual(try parse("lock", "release", "--all"), .lock(.release(paths: [], all: true)))
        XCTAssertEqual(try parse("lock", "wait", "a.txt"), .lock(.wait(path: "a.txt", timeout: 90)))
        XCTAssertEqual(try parse("lock", "wait", "a.txt", "--timeout", "540"), .lock(.wait(path: "a.txt", timeout: 540)))
        XCTAssertEqual(try parse("lock", "wait", "--timeout", "2m", "--", "-a.txt"), .lock(.wait(path: "-a.txt", timeout: 120)))
        XCTAssertEqual(try parse("lock", "check", "--staged"), .lock(.check))
        for agent in [EditHook.Agent.claude, .codex, .grok, .gemini] {
            XCTAssertEqual(try parse("lock", "edit-hook", "--agent", agent.rawValue, "--socket", "/s"), .lock(.editHook(agent)))
        }
        XCTAssertEqual(try CLIArguments.parse(["lock", "edit-hook", "--agent", "grok", "--socket", "/s"]).socket, "/s")
    }

    func testAnythingElseIsAUsageError() {
        for args in [["lock"], ["lock", "steal"], ["lock", "list", "a", "b"], ["lock", "why"], ["lock", "why", "a", "b"], ["lock", "add"],
                     ["lock", "add", "--shared"], ["lock", "add", "--all", "a"], ["lock", "add", ""], ["lock", "release"],
                     ["lock", "release", "--all", "a"], ["lock", "release", "a", ""], ["lock", "wait"], ["lock", "wait", "a", "b"],
                     ["lock", "wait", ""], ["lock", "wait", "a", "--timeout", "600"], ["lock", "wait", "a", "--timeout", "541"],
                     ["lock", "wait", "a", "--timeout", "-1"], ["lock", "wait", "a", "--timeout", "soon"], ["lock", "check"],
                     ["lock", "check", "--staged", "a"], ["lock", "edit-hook"], ["lock", "edit-hook", "--agent", "opencode"]] {
            XCTAssertThrowsError(try CLIArguments.parse(args), "\(args)") { XCTAssertTrue($0 is CLIUsageError, "\(args)") }
        }
    }

    // MARK: Help

    func testEveryVerbHasAPageAndTheHiddenOnesHaveNone() {
        for topic in ["lock", "lock list", "lock why", "lock add", "lock release", "lock wait"] {
            XCTAssertEqual(CLIHelp.topic(for: topic.components(separatedBy: " ")), topic)
            let text = CLIHelp.text(for: topic)
            XCTAssertTrue(text.hasPrefix("flightdeck \(topic) — "), topic)
            for line in text.components(separatedBy: "\n") where !line.hasPrefix("  flightdeck") { XCTAssertLessThanOrEqual(line.count, 80, line) }
        }
        let everything = ([CLIHelp.overview] + (CLIHelp.pages.map(\.name) + CLIHelp.families.map(\.name)).map { CLIHelp.text(for: $0) }).joined()
        XCTAssertTrue(everything.contains("lock wait"))
        for hidden in ["edit-hook", "lock check", "--staged", "FLIGHT_DECK_SWARM"] { XCTAssertFalse(everything.contains(hidden), hidden) }
        XCTAssertTrue(CLIHelp.text(for: "raw").contains("→ flightdeck lock"))
    }

    func testTurningFlightControlOnAndOffIsSaidInTheNewWords() {
        let page = CLIHelp.text(for: "project flight-control").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(page.contains("installs Flight Deck's commit guard and the task sync hook"), page)
        XCTAssertFalse(page.contains("Agent Mail"), page)
        XCTAssertFalse(page.contains("reservations"), page)
        XCTAssertTrue(LifecycleCommandRunner.turnOffWarning.contains("agents' file locks are released"))
        XCTAssertFalse(LifecycleCommandRunner.turnOffWarning.contains("reservations"))
    }

    // MARK: Which file a path means

    func testAPathIsTakenFromTheFolderItExistsInElseFromTheCheckout() throws {
        try rig.write("sub/here.txt", "")
        try rig.write("sub/both.txt", "")
        try rig.write("both.txt", "")
        try FileManager.default.createSymbolicLink(atPath: rig.repo.path + "/sub/link", withDestinationPath: "gone")
        let root = rig.repo.path
        for (typed, meant) in [("here.txt", "\(root)/sub/here.txt"), ("both.txt", "\(root)/sub/both.txt"), ("link", "\(root)/sub/link"),
                               ("sub/here.txt", "\(root)/sub/here.txt"), ("new.txt", "\(root)/new.txt"), ("src/**", "\(root)/src/**"),
                               ("./new.txt", "\(root)/sub/./new.txt"), ("../new.txt", "\(root)/sub/../new.txt"),
                               ("/else/where.txt", "/else/where.txt"), ("stack:db", "stack:db")] {
            for verb in ["wait", "why", "release"] {
                XCTAssertEqual(asked(try run(verb, typed, in: "sub"))?.paths, [meant], "\(verb) \(typed)")
            }
        }
    }

    func testAddTakesItsPathsFromTheCurrentFolder() throws {
        try rig.write("sub/a.txt", "")
        XCTAssertEqual(asked(try run("add", "--shared", "new.txt", "src/**", "/else/where.txt", "stack:db", in: "sub")),
                       WireLockRequest(op: "add", paths: [rig.repo.path + "/sub/new.txt", rig.repo.path + "/sub/src/**", "/else/where.txt", "stack:db"],
                                       shared: true))
    }

    func testEveryReleaseNamesItsCheckout() throws {
        try rig.write("sub/a.txt", "")
        XCTAssertEqual(asked(try run("release", "--all", in: "sub")), WireLockRequest(op: "release", checkout: rig.repo.path, all: true))
        XCTAssertEqual(asked(try run("release", "a.txt", in: "sub")),
                       WireLockRequest(op: "release", paths: [rig.repo.path + "/sub/a.txt"], checkout: rig.repo.path))
        XCTAssertEqual(asked(try run("release", "/x/a.txt", "stack:db"))?.checkout, rig.repo.path)
    }

    func testOutsideARepositoryAPathIsTakenFromTheCurrentFolder() throws {
        XCTAssertEqual(asked(try run("why", "a.txt", in: ".."))?.paths, [rig.repo.path + "/../a.txt"])
        XCTAssertNil(asked(try run("release", "--all", in: ".."))?.checkout)
    }

    // MARK: wait

    func testWaitAsksEveryTwoSecondsUntilTheFileIsFree() throws {
        try rig.write("a.txt", "")
        let t = try run("wait", "a.txt")
        XCTAssertEqual(asked(t), WireLockRequest(op: "wait", paths: [rig.repo.path + "/a.txt"]))
        for polls in 2...5 {
            answer(t, "held", heldText)
            XCTAssertNil(code)
            pass(2)
            XCTAssertEqual(t.sent.count, polls)
        }
        answer(t, "ok", locks: [lock("a.txt")])
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, ["a.txt is yours to edit."])
        XCTAssertEqual(err, [])
    }

    func testAWaitForAPatternOnlySaysItIsFree() throws {
        let t = try run("wait", "src/**")
        answer(t, "ok")
        XCTAssertEqual(out, ["src/** is free."])
        XCTAssertEqual(code, 0)
    }

    func testAWaitThatRunsOutSaysWhoHoldsTheFile() throws {
        let t = try run("wait", "a.txt", "--timeout", "30")
        answer(t, "held", heldText)
        pass(30)
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["Waited 30 s. The file is not free yet.", heldText])
    }

    func testAWaitTheAppNeverAnswersRunsOutToo() throws {
        _ = try run("wait", "a.txt")
        pass(90)
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["Waited 90 s. Flight Deck did not answer."])
    }

    func testAWaitThatWouldNeverEndIsExitThree() throws {
        let text = "Waiting would never end: RedElk is waiting for b.txt, which you hold. Commit those files first, then wait again."
        let t = try run("wait", "a.txt")
        answer(t, "held", heldText)
        pass(2)
        answer(t, "deadlock", text, locks: [lock("b.txt")])
        XCTAssertEqual(code, 3)
        XCTAssertEqual(err, [text])
    }

    /// The app is swapped while an agent waits: the wait goes on with the new one, in one loop of polls.
    func testAWaitGoesOnThroughAnAppSwap() throws {
        let t = try run("wait", "a.txt")
        answer(t, "held", heldText)
        t.onDisconnect?(nil)
        XCTAssertNil(code)
        pass(2)
        XCTAssertEqual(t.sent.count, 1, "nothing is sent while there is no connection")
        pass(1)
        XCTAssertEqual(t.connects.count, 2)
        t.onDisconnect?(nil)
        pass(1)
        XCTAssertEqual(t.connects.count, 3, "and it is not up yet")
        t.ready()
        XCTAssertEqual(t.sent.count, 2)
        answer(t, "held", heldText)
        pass(2)
        XCTAssertEqual(t.sent.count, 3)
        answer(t, "ok", locks: [lock("a.txt")])
        XCTAssertEqual(code, 0)
    }

    /// Just after it starts, the app has not read the project's checkout yet and answers `unmanaged`.
    func testAWaitForgivesAnAppThatIsStillStarting() throws {
        let t = try run("wait", "a.txt")
        answer(t, "unmanaged")
        pass(2)
        answer(t, "unmanaged")
        pass(2)
        answer(t, "held", heldText)
        XCTAssertNil(code)
        for _ in 1...2 { pass(2); answer(t, "unmanaged") }
        XCTAssertNil(code)
        pass(2)
        answer(t, "unmanaged")
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["Flight Deck keeps no file locks for this tab."])
    }

    // MARK: The other verbs

    func testListAsksAboutTheProjectNamedElseTheCallersOwn() throws {
        XCTAssertEqual(asked(try run("list")), WireLockRequest(op: "list"))
        XCTAssertEqual(asked(try run("list", "app")), WireLockRequest(op: "list", paths: ["/w/app"]))
        let t = try run("list", "nope")
        XCTAssertEqual(t.sent, [])
        XCTAssertEqual(code, 2)
    }

    func testListPrintsATable() throws {
        let t = try run("list", isTTY: true)
        answer(t, "ok", locks: [lock("src/a.txt"), lock("stack:db", agent: "Wren", task: nil, mode: "shared", minutes: 90)])
        XCTAssertEqual(code, 0)
        // Foundation words the age, and not the same way on every macOS.
        func ago(_ minutes: Double) -> String { CLIOutput.relative(Date() - minutes * 60, now: Date()) }
        XCTAssertEqual(out.joined(separator: "\n"), """
        FILE       AGENT    TASK  MODE       SINCE
        src/a.txt  BlueFox  fd-1  exclusive  \(ago(4))
        stack:db   Wren     -     shared     \(ago(90))
        """)
        let two = try run("list", isTTY: true)
        answer(two, "ok", locks: [lock("a.txt"), lock("b.txt", project: "/w/site")])
        XCTAssertTrue(out[0].hasPrefix("PROJECT  FILE"), out[0])
        XCTAssertTrue(out[0].contains("\nsite     b.txt"), out[0])
        let none = try run("list", isTTY: true)
        answer(none, "ok")
        XCTAssertEqual(out, ["No file locks."])
    }

    func testListPrintsJSONWhenAskedOrPiped() throws {
        let t = try run("list")
        answer(t, "ok", locks: [lock("a.txt")])
        XCTAssertEqual(try JSONDecoder().decode([WireLock].self, from: Data(out[0].utf8)).map(\.path), ["a.txt"])
        let none = try run("list", "--json", isTTY: true)
        answer(none, "ok")
        XCTAssertEqual(out, ["[]"])
    }

    func testWhySaysWhoIsEditing() throws {
        let free = try run("why", "a.txt")
        XCTAssertEqual(asked(free), WireLockRequest(op: "why", paths: [rig.repo.path + "/a.txt"], checkout: rig.repo.path))
        answer(free, "ok", "Nobody is editing a.txt.")
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, ["Nobody is editing a.txt."])
        let held = try run("why", "/w/app/a.txt")
        XCTAssertNil(asked(held)?.checkout, "an absolute path says which project it is in")
        answer(held, "held", "a.txt is being edited by BlueFox (task fd-1).", locks: [lock("a.txt")])
        XCTAssertEqual(code, 1)
        XCTAssertEqual(out, ["a.txt is being edited by BlueFox (task fd-1)."])
        let elsewhere = try run("why", "/nowhere/a.txt")
        answer(elsewhere, "ok")
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, ["Flight Deck keeps no file locks for /nowhere/a.txt."])
    }

    func testAddSaysWhatItLockedOrWhoHasIt() throws {
        let t = try run("add", "a.txt", "stack:db")
        answer(t, "ok", locks: [lock("a.txt"), lock("stack:db")])
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, ["Locked a.txt.", "Locked stack:db."])
        let nothing = try run("add", "Package.resolved")
        answer(nothing, "ok", "Nothing was locked: these files are never locked, or are not in this project.")
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, ["Nothing was locked: these files are never locked, or are not in this project."])
        let held = try run("add", "a.txt")
        answer(held, "held", heldText, locks: [lock("a.txt")])
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, [heldText])
        let shell = try run("add", "a.txt")
        answer(shell, "unmanaged", "Only a Flight Deck tab can hold a lock.")
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["Only a Flight Deck tab can hold a lock."])
    }

    func testReleaseSaysWhatItFreed() throws {
        let t = try run("release", "--all")
        answer(t, "ok", locks: [lock("a.txt"), lock("b.txt")])
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, ["Released a.txt.", "Released b.txt."])
        let none = try run("release", "a.txt")
        answer(none, "ok")
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, ["There was nothing to release."])
        let theirs = try run("release", "a.txt")
        answer(theirs, "held", heldText)
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, [heldText])
    }

    func testAnAppThatCannotAnswerIsExitOne() throws {
        for args in [["list"], ["why", "a"], ["add", "a"], ["release", "a"], ["wait", "a"]] {
            for (code, said) in [("unsupported", "flightdeck: this Flight Deck has no file locks. Update it."), ("out_of_scope", "out_of_scope")] {
                let t = args.count == 1 ? try run(args[0]) : try run(args[0], args[1])
                guard case .req(let cid, _)? = t.sent.last else { return XCTFail("\(args)") }
                t.push(.err(cid: cid, code: code))
                XCTAssertEqual(self.code, 1, "\(args)")
                XCTAssertEqual(err, [said], "\(args)")
            }
        }
    }

    func testNoAppIsSixtyNine() throws {
        for args in [["list"], ["wait", "a"]] {
            let transport = FakeTransport()
            let runner = CLIRunner(invocation: try CLIArguments.parse(["lock"] + args), transport: transport,
                                   context: CLIContext(selfID: nil, cwd: rig.repo.path, json: false, isTTY: false),
                                   out: { _ in }, err: { _ in }, finish: { self.code = $0 }, schedule: { _, _ in })
            runner.run()
            transport.onDisconnect?(nil)
            XCTAssertEqual(code, 69, "\(args)")
        }
    }

    /// A refusal with no words in it is still said in words.
    func testAHeldAnswerWithNoTextNamesItsLock() {
        XCTAssertEqual(WireLockReply(status: "held", text: "Said.").refusal, "Said.")
        XCTAssertEqual(WireLockReply(status: "held", locks: [lock("a.txt")]).refusal, "a.txt is being edited by BlueFox.")
        XCTAssertEqual(WireLockReply(status: "held").refusal, "Another agent is editing this file.")
    }
}
