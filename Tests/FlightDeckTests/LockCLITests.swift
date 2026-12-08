import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// `flightdeck lock`: parsing, what each verb sends, what it prints and how it exits.
@MainActor
final class LockCLITests: XCTestCase {
    private var rig: LockCLIRig!
    private var out: [String] = []
    private var err: [String] = []
    private var code: Int32?
    private var scheduled: [(TimeInterval, () -> Void)] = []

    override func setUp() async throws { rig = try LockCLIRig() }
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
        XCTAssertEqual(try parse("lock", "wait", "a.txt", "--timeout", "1"), .lock(.wait(path: "a.txt", timeout: 1)))
        XCTAssertEqual(try parse("lock", "wait", "a.txt", "--timeout", "540"), .lock(.wait(path: "a.txt", timeout: 540)))
        XCTAssertEqual(try parse("lock", "wait", "--timeout", "2m", "--", "-a.txt"), .lock(.wait(path: "-a.txt", timeout: 120)))
        XCTAssertEqual(try parse("lock", "check", "--staged"), .lock(.check))
        XCTAssertEqual(try parse("lock", "cutover", "--dry-run"), .lock(.cutover(paths: [])))
        XCTAssertEqual(try parse("lock", "cutover", "a", "--dry-run", "/b"), .lock(.cutover(paths: ["a", "/b"])))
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
                     ["lock", "wait", "a", "--timeout", "-1"], ["lock", "wait", "a", "--timeout", "0"], ["lock", "wait", "a", "--timeout", "0s"],
                     ["lock", "wait", "a", "--timeout", "soon"], ["lock", "check"],
                     ["lock", "check", "--staged", "a"], ["lock", "cutover"], ["lock", "cutover", "a"],
                     ["lock", "cutover", "--dry-run", ""], ["lock", "cutover", "--dry-run", "--force"], ["lock", "cutover", "--force"], ["lock", "edit-hook"], ["lock", "edit-hook", "--agent", "opencode"]] {
            XCTAssertThrowsError(try CLIArguments.parse(args), "\(args)") { XCTAssertTrue($0 is CLIUsageError, "\(args)") }
        }
    }

    // MARK: Help

    func testEveryVerbHasAPageAndTheHiddenOnesHaveNone() {
        for topic in ["lock", "lock list", "lock why", "lock add", "lock release", "lock wait", "lock cutover"] {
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

    /// What a refusal tells the agent to type: the same file from any folder.
    func testAPathFromTheTopOfTheCheckout() throws {
        try rig.write("package.json", "")
        try rig.write("web/package.json", "")
        for (typed, meant) in [(":/package.json", "/package.json"), (":/web/package.json", "/web/package.json"),
                               (":/src/**", "/src/**"), (":/a:b.txt", "/a:b.txt")] {
            for verb in ["wait", "why", "add", "release"] {
                let request = asked(try run(verb, typed, in: "web"))
                XCTAssertEqual(request?.paths, [rig.repo.path + meant], "\(verb) \(typed)")
            }
        }
        XCTAssertEqual(asked(try run("why", ":/package.json", in: "web"))?.checkout, rig.repo.path)
        for verb in ["wait", "why", "add", "release"] {
            XCTAssertEqual(try run(verb, ":/a.txt", in: "..").sent, [], verb)
            XCTAssertEqual(code, 2, "\(verb): there is no checkout")
            XCTAssertEqual(err, ["flightdeck: :/a.txt is from the top of a checkout, and this folder is not in one"])
            XCTAssertThrowsError(try CLIArguments.parse(["lock", verb, ":/"]), "\(verb): no file")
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
        XCTAssertEqual(asked(try run("release", "stack:db"))?.checkout, rig.repo.path)
        XCTAssertEqual(asked(try run("release", "/x/a.txt", "stack:db"))?.checkout, rig.repo.path)
        // From anywhere: the checkout the file is in.
        XCTAssertEqual(asked(try run("release", rig.repo.path + "/gone/too/a.txt", in: ".."))?.checkout, rig.repo.path)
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

    /// The file that was locked, not the words that were typed: a mistake shows.
    func testAWaitSaysWhichFileItLocked() throws {
        try rig.write("web/package.json", "")
        let t = try run("wait", "package.json", in: "web")
        answer(t, "ok", locks: [lock("web/package.json")])
        XCTAssertEqual(out, ["web/package.json is yours to edit."])
    }

    func testAWaitForAPatternOnlySaysItIsFree() throws {
        for typed in ["src/**", ":/src/**", rig.repo.path + "/src/**"] {
            let t = try run("wait", typed)
            answer(t, "ok")
            XCTAssertEqual(out, ["src/** is free."], typed)
            XCTAssertEqual(code, 0)
        }
        let token = try run("wait", "stack:db")
        answer(token, "ok")
        XCTAssertEqual(out, ["stack:db is free."])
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
        XCTAssertNil(code, "its question may be answered yet")
        pass(2)
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["Waited 90 s. Flight Deck did not answer."])
    }

    /// The app may have locked the file for a question it has not answered yet, so "not free" could
    /// be false: the last answer decides.
    func testAWaitThatRunsOutInTheMiddleOfAQuestionTakesItsAnswer() throws {
        let granted = try run("wait", "a.txt")
        answer(granted, "held", heldText)
        pass(2)
        pass(90)
        answer(granted, "ok", locks: [lock("a.txt")])
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, ["a.txt is yours to edit."])
        XCTAssertEqual(err, [])

        let held = try run("wait", "a.txt")
        answer(held, "held", heldText)
        pass(2)
        pass(90)
        answer(held, "held", heldText)
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["Waited 90 s. The file is not free yet.", heldText])
        XCTAssertEqual(held.sent.count, 2, "and it asks no more")

        let lost = try run("wait", "a.txt")
        answer(lost, "held", heldText)
        pass(2)
        pass(90)
        pass(2)
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["Waited 90 s. Flight Deck did not answer."])
    }

    func testAWaitThatRunsOutWithNoAppSaysSo() throws {
        let gone = try run("wait", "a.txt")
        answer(gone, "held", heldText)
        gone.onDisconnect?(nil)
        pass(90)
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["Waited 90 s. Flight Deck is not running."])

        let goneLast = try run("wait", "a.txt")
        answer(goneLast, "held", heldText)
        pass(2)
        pass(90)
        goneLast.onDisconnect?(nil)
        pass(2)
        XCTAssertEqual(err, ["Waited 90 s. Flight Deck is not running."], "nor in the middle of a question")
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
        let odd = try run("list", isTTY: true)
        answer(odd, "ok", locks: [lock("a\u{1b}[31m\n.txt", agent: String(repeating: "n", count: 61), task: "t\n1")])
        XCTAssertTrue(out[0].contains("\na?[31m?.txt  \(String(repeating: "n", count: 59))…  t?1 "), out[0])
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
        XCTAssertEqual(WireLockReply(status: "held", locks: [lock("a\n.txt")]).refusal, "Flight Deck: a?.txt is being edited by BlueFox.")
        XCTAssertEqual(WireLockReply(status: "held").refusal, "Flight Deck: another agent is editing this file.")
    }

    // MARK: cutover

    private struct Entry: Equatable { var what: String; var modified: Date?; var created: Date?; var changed: Int }

    /// Every file's contents, mode and dates.
    private func snapshot(_ r: HookRig) -> [String: Entry] {
        var out: [String: Entry] = [:]
        for (name, what) in r.tree(r.repo) {
            let path = r.repo.path + "/" + name, found = try? FileManager.default.attributesOfItem(atPath: path)
            var info = stat()
            lstat(path, &info)
            out[name] = Entry(what: what, modified: found?[.modificationDate] as? Date, created: found?[.creationDate] as? Date, changed: info.st_ctimespec.tv_sec)
        }
        return out
    }

    private func dryRun(_ paths: [String], in domain: String, _ rigs: [HookRig]) -> Int32 {
        out = []; err = []
        return CutoverDryRun.run(paths, cwd: rigs.first?.root.path ?? "/", domain: domain, record: rig.root.appendingPathComponent("am-cutover"),
                                 hooks: { project in rigs.first { project.path.hasPrefix($0.root.path) }!.hooks(at: project) },
                                 knownRunners: rigs.reduce(into: []) { $0.formUnion($1.runners) },
                                 out: { self.out.append($0) }, err: { self.err.append($0) })
    }

    /// The app's own preferences, in a file.
    private func preferences(on: [String], off: [String] = [], more: [String: Any] = [:]) throws -> String {
        var preferences = Preferences()
        for path in on { preferences.projectSettings[path] = ProjectSettings(flywheelEnabled: true) }
        for path in off { preferences.projectSettings[path] = ProjectSettings(flywheelEnabled: false) }
        let file = rig.root.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let blob = try JSONEncoder().encode(preferences.storedForOlderBuilds())
        try PropertyListSerialization.data(fromPropertyList: more.merging(["preferences.v1": blob]) { $1 }, format: .binary, options: 0).write(to: file)
        return file.path
    }

    func testADryRunChangesNothing() throws {
        let rigs = try HookRig.Shape.allCases.map { shape in
            let r = try HookRig()
            try r.make(shape)
            return r
        }
        defer { rigs.forEach { $0.cleanUp() } }
        let off = try HookRig()
        defer { off.cleanUp() }
        let domain = try preferences(on: rigs.map(\.repo.path), off: [off.repo.path])
        let saved = try Data(contentsOf: URL(fileURLWithPath: domain))
        let before = rigs.map(snapshot), config = try rigs.map { try $0.git("config", "-l") }
        XCTAssertEqual(dryRun([], in: domain, rigs), 0)
        XCTAssertEqual(rigs.map(snapshot), before)
        XCTAssertEqual(try rigs.map { try $0.git("config", "-l") }, config)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: domain)), saved)
        XCTAssertEqual(err, [])

        XCTAssertEqual(out.first, "Dry run: nothing was changed.")
        XCTAssertEqual(out[1], "When it starts, Flight Deck will change the git hooks of 5 repositories.")
        XCTAssertEqual(out.filter { $0.hasPrefix("/") }, rigs.map(\.repo.path).sorted())
        for r in rigs {
            let mine = out.drop { $0 != r.repo.path }.dropFirst().prefix { $0 != "" }
            let plan = try r.hooks().cutover(knownRunners: r.runners)
            XCTAssertFalse(plan.plan.changesNothing)
            XCTAssertEqual(Array(mine), plan.lines.map { "  " + $0 })
        }
        XCTAssertTrue(out.contains("    pre-commit: secret scan (gitleaks), .githooks/pre-commit"), "\(out)")
    }

    func testADryRunOfNamedProjectsReadsNoPreferences() throws {
        let r = try HookRig()
        defer { r.cleanUp() }
        try r.make(.b)
        for path in [r.repo.path, "my repo", "./my repo/"] {
            XCTAssertEqual(dryRun([path], in: "/nowhere.plist", [r]), 0)
            XCTAssertEqual(out.filter { $0.hasPrefix("/") }, [r.repo.path], path)
        }
    }

    func testADryRunWithNoProjects() throws {
        XCTAssertEqual(dryRun([], in: try preferences(on: [], off: ["/a"]), []), 0)
        XCTAssertEqual(out, ["Flight Control is on in no project, so there is nothing to change."])
        let unreadable = rig.root.appendingPathComponent("odd.plist")
        try PropertyListSerialization.data(fromPropertyList: ["preferences.v1": Data("[]".utf8)], format: .binary, options: 0).write(to: unreadable)
        for domain in [unreadable.path, rig.root.path + "/none.plist"] {
            XCTAssertEqual(dryRun([], in: domain, []), 1, domain)
            XCTAssertEqual(out, [])
            XCTAssertTrue((err.first ?? "").hasPrefix("flightdeck: Flight Deck's preferences cannot be read"), "\(err)")
        }
    }

    /// It says what the app will do, and the app may do nothing.
    func testADryRunSaysWhatTheAppWillNotDo() throws {
        let r = try HookRig()
        defer { r.cleanUp() }
        try r.make(.b)
        let folder = rig.root.appendingPathComponent("am-cutover"), on = try preferences(on: [r.repo.path])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let will = "When it starts, Flight Deck will change the git hooks of 1 repository.", wont = "Flight Deck will change NOTHING when it starts. "
        XCTAssertEqual(dryRun([], in: on, [r]), 0)
        XCTAssertEqual(out[1], will)

        for off: Any in [false, "NO"] {
            XCTAssertEqual(dryRun([], in: try preferences(on: [r.repo.path], more: ["FlightDeckHookCutover": off]), [r]), 0)
            XCTAssertEqual(out[1], wont + "Its FlightDeckHookCutover setting is off.")
            XCTAssertTrue(out.contains("  What changes, in this order:"), "\(out)")
        }
        XCTAssertEqual(dryRun([], in: try preferences(on: [r.repo.path], more: ["FlightDeckHookCutover": true]), [r]), 0)
        XCTAssertEqual(out[1], will)

        let attempts = folder.appendingPathComponent("attempts")
        try Data("1".utf8).write(to: attempts)
        XCTAssertEqual(dryRun([], in: on, [r]), 0)
        XCTAssertEqual(out[1], will)
        try Data("2".utf8).write(to: attempts)
        XCTAssertEqual(dryRun([], in: on, [r]), 0)
        XCTAssertEqual(out[1], wont + "Flight Deck stopped twice while it looked after git hooks, so now it leaves them alone. To let it try again, delete \(attempts.path).")
        try FileManager.default.removeItem(at: attempts)

        var record = CutoverRecord()
        record.done = [r.repo.path + "/.git"]
        try r.apply(.cutover)
        let state = folder.appendingPathComponent("state.json")
        try JSONEncoder().encode(record).write(to: state)
        XCTAssertEqual(dryRun([], in: on, [r]), 0)
        XCTAssertEqual(out[1], "When it starts, Flight Deck will change the git hooks of 0 repositories. 1 is done already.")
        XCTAssertTrue(out.contains("  Done already, so it is left as it is."), "\(out)")
        try Data("odd".utf8).write(to: state)
        XCTAssertEqual(dryRun([], in: on, [r]), 0)
        XCTAssertEqual(out[1], wont + "\(state.path) cannot be read.")
    }

    /// The dry run is in the user's shell, whose git config the app may not see.
    func testADryRunReadsGitsConfigAsTheAppWill() throws {
        let r = try HookRig()
        defer { r.cleanUp() }
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.scan)
        let file = r.root.appendingPathComponent("user config")
        try "[core]\n\thooksPath = /else/where\n".write(to: file, atomically: true, encoding: .utf8)
        func lines(_ config: String) -> [String] {
            CutoverPlan.dryRun([r.repo], hooks: CutoverDryRun.hooks(r.env.merging(["GIT_CONFIG_GLOBAL": config]) { $1 }))
        }
        let refused = lines(file.path)
        XCTAssertTrue(refused.contains { $0.hasPrefix("  Will NOT be changed: In your shell, git's core.hooksPath is /else/where. Flight Deck sees that it is not set.") }, "\(refused)")
        XCTAssertTrue(refused.contains("    pre-commit: secret scan (gitleaks), .git/hooks/pre-commit"), "\(refused)")
        XCTAssertFalse(lines("/dev/null").contains { $0.contains("NOT") })
    }

    /// The built one, with no app to reach.
    func testTheDryRunNeedsNoApp() async throws {
        // Not this Mac's own preferences and record.
        let home = ["CFFIXED_USER_HOME": rig.root.path, "FLIGHT_DECK_CONTROL_SOCKET": rig.socket]
        let run = try await rig.flightdeck(["lock", "cutover", "--dry-run", rig.repo.path], environment: home)
        XCTAssertEqual(run.status, 0, run.stderr)
        XCTAssertTrue(run.stdout.hasPrefix("Dry run: nothing was changed.\n"), run.stdout)
        XCTAssertTrue(run.stdout.contains("\n\(rig.repo.path)\n  Keeps running: nothing, because no other hook runs here.\n"), run.stdout)
        XCTAssertEqual(run.stderr, "")
        let hooks = try FileManager.default.contentsOfDirectory(atPath: rig.repo.path + "/.git/hooks")
        XCTAssertFalse(hooks.contains("pre-commit"))

        let wet = try await rig.flightdeck(["lock", "cutover", rig.repo.path])
        XCTAssertEqual(wet.status, 2)
        XCTAssertTrue(wet.stderr.hasPrefix("flightdeck: lock cutover: Flight Deck does this by itself when it starts. To see what it will change, add --dry-run\n"), wet.stderr)
        XCTAssertEqual(wet.stdout, "")
    }
}
