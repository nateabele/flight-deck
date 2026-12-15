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
        try runArgs(args, json: json, isTTY: isTTY)
    }

    private func runArgs(_ args: [String], json: Bool = false, isTTY: Bool = true) throws -> FakeTransport {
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

    /// The forms the Integrator's prompts give it, word for word.
    func testTheFourCanNameTheirQuestion() throws {
        XCTAssertEqual(try parse("resolved", "--about", "5d41402abc4b"), .landing(.resolved(intake: nil, about: "5d41402abc4b")))
        XCTAssertEqual(try parse("blame", "fd-1", "--about", "9e107d9d372b", "--reason", "r"),
                       .landing(.blame(tasks: ["fd-1"], reason: "r", intake: nil, about: "9e107d9d372b")))
        XCTAssertEqual(try parse("file", "--about", "9e107d9d372b", "--title", "T", "--body", "b"),
                       .landing(.file(title: "T", body: "b", intake: nil, about: "9e107d9d372b")))
        XCTAssertEqual(try parse("not-ours", "--about", "9e107d9d372b", "--reason", "r"),
                       .landing(.notOurs(reason: "r", intake: nil, about: "9e107d9d372b")))
        XCTAssertEqual(try parse("resolved", "--intake", "Parser", "--about", "5d41402abc4b"),
                       .landing(.resolved(intake: "Parser", about: "5d41402abc4b")))
    }

    /// Dropped, an empty id would turn the answer into one for whatever question is open.
    func testAnEmptyQuestionIsRefused() {
        for args in [["resolved"], ["blame", "fd-1", "--reason", "r"], ["file", "--title", "T"], ["not-ours", "--reason", "r"]] {
            for end in [["--about"], ["--about", ""], ["--about", " "]] {
                XCTAssertThrowsError(try CLIArguments.parse(["landing"] + args + end), "\(args + end)") { XCTAssertTrue($0 is CLIUsageError) }
            }
        }
        for args in [["status"], ["log", "Parser"], ["retry", "Parser"]] {
            XCTAssertThrowsError(try CLIArguments.parse(["landing"] + args + ["--about", "5d41402abc4b"]), "\(args)")
        }
    }

    func testABodyComesFromAFileAsPeerSendDoes() throws {
        let input = CLIInputs.MessageSource(readFile: { _ in "from a file\n" }, readStdin: { "from stdin" })
        XCTAssertEqual(try parse("file", "--title", "T", "--file", "b.md", input: input), .landing(.file(title: "T", body: "from a file", intake: nil)))
        XCTAssertEqual(try parse("file", "--title", "T", "--body", "-", input: input), .landing(.file(title: "T", body: "from stdin", intake: nil)))
        XCTAssertEqual(try parse("not-ours", "--file", "r.md", input: input), .landing(.notOurs(reason: "from a file", intake: nil)))
        XCTAssertThrowsError(try parse("file", "--title", "T", "--body", "x", "--file", "b.md", input: input))
    }

    /// Each bad form is refused as a usage error, and says what is wrong.
    func testBadFormsAreUsageErrors() {
        let bad: [(args: [String], says: String)] = [
            ([], "missing subcommand"),
            (["nonsense"], "unknown subcommand"),
            (["log"], "missing intake"),
            (["retry"], "missing intake"),
            (["blame", "--reason", "r"], "missing task"),
            (["blame", "fd-1"], "missing --reason"),
            (["file"], "missing --title"),
            (["file", "--title", ""], "--title"),
            (["not-ours"], "missing --reason"),
            (["status", "--reason", "x"], "unknown flag"),
        ]
        for form in bad {
            XCTAssertThrowsError(try CLIArguments.parse(["landing"] + form.args), "\(form.args)") { error in
                guard let usage = error as? CLIUsageError else { return XCTFail("\(form.args): \(error)") }
                XCTAssertTrue("\(usage)".contains(form.says) || usage.message.contains(form.says), "\(form.args): \(usage.message)")
            }
        }
    }

    // MARK: text safety

    /// Both kinds of quotes, a newline and a line that starts with "- ".
    private let awkward = "it's \"bad\"\n- first\nsecond: $HOME `x`"

    func testAwkwardTextArrivesWhole() throws {
        let words = [awkward, "--no-ff breaks the table", "- starts like a list", "--"]
        for text in words.dropLast() {
            XCTAssertEqual(try parse("blame", "fd-1", "--reason", text), .landing(.blame(tasks: ["fd-1"], reason: text, intake: nil)))
            XCTAssertEqual(try parse("not-ours", "--reason", text), .landing(.notOurs(reason: text, intake: nil)))
            XCTAssertEqual(try parse("file", "--title", "T", "--body", text), .landing(.file(title: "T", body: text, intake: nil)))
        }
        XCTAssertEqual(try parse("file", "--title", "It's \"fine\"", "--body", "b"), .landing(.file(title: "It's \"fine\"", body: "b", intake: nil)))
        XCTAssertEqual(try parse("file", "--title", "--no-ff, then what", "--body", "b"), .landing(.file(title: "--no-ff, then what", body: "b", intake: nil)))
    }

    func testAwkwardTextIsSentWhole() throws {
        XCTAssertEqual(asked(try run("blame", "fd-1", "--reason", awkward))?.text, awkward)
        XCTAssertEqual(asked(try run("not-ours", "--reason", "--no-ff broke it"))?.text, "--no-ff broke it")
        let t = try run("file", "--title", "It's \"red\"", "--body", awkward)
        XCTAssertEqual(asked(t), WireLandingRequest(op: "file", title: "It's \"red\"", text: awkward))
    }

    func testATitleOfOnlySpaceOrNewlinesIsRefused() {
        for title in ["", "  ", "\n", " \n\t \n"] {
            XCTAssertThrowsError(try parse("file", "--title", title), "[\(title)]") { XCTAssertTrue($0 is CLIUsageError) }
        }
    }

    func testATitleWithANewlineIsRefused() {
        for title in ["two\nlines", "trailing\n", "\nleading", "a\r\nb"] {
            XCTAssertThrowsError(try parse("file", "--title", title), "[\(title)]") { error in
                XCTAssertTrue(error is CLIUsageError)
                XCTAssertTrue((error as? CLIUsageError)?.message.contains("one line") == true, "\(error)")
            }
        }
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

    func testTheFourSendTheQuestionTheyAnswer() throws {
        let about = "9e107d9d372b"
        XCTAssertEqual(asked(try run("resolved", "--about", about)), WireLandingRequest(op: "resolved", about: about))
        XCTAssertEqual(asked(try run("blame", "fd-1", "--reason", "r", "--about", about)),
                       WireLandingRequest(op: "blame", tasks: ["fd-1"], text: "r", about: about))
        XCTAssertEqual(asked(try run("file", "--title", "T", "--about", about)), WireLandingRequest(op: "file", title: "T", about: about))
        XCTAssertEqual(asked(try run("not-ours", "--reason", "r", "--about", about)), WireLandingRequest(op: "not-ours", text: "r", about: about))
    }

    /// The Integrator commits nothing, and `not-ours` puts the branch on main: the page must not say otherwise.
    func testTheHelpMatchesWhatTheAnswersDo() throws {
        let page = CLIHelp.text(for: "landing integrator")
        for verb in ["resolved", "blame TASK...", "file", "not-ours"] {
            XCTAssertTrue(page.contains("flightdeck landing \(verb) [--about ID]"), "\(verb) in: \(page)")
        }
        XCTAssertTrue(page.contains("git add"))
        XCTAssertFalse(page.contains("is committed"))
        let flat = page.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for part in ["only a person may leave it out", "all the other tests ran", "BLOCKED:"] { XCTAssertTrue(flat.contains(part), "\(part) in: \(page)") }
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

    func testUsageExitsTwoFromTheRunnerAndAsksNothing() throws {
        for args in [["blame", "fd-1", "--reason", "r", "--intake", "Nope"], ["status", "nowhere"], ["resolved", "--intake", "Nope"]] {
            let t = try runArgs(args)
            XCTAssertEqual(code, 2, "\(args)")
            XCTAssertFalse(err.isEmpty, "\(args)")
            XCTAssertFalse(t.sent.contains { if case .req(_, .landing) = $0 { return true } else { return false } }, "\(args)")
        }
    }

    // MARK: an answer this build does not know

    private var everyVerb: [[String]] {
        [["status"], ["log", "Parser"], ["retry", "Parser"], ["resolved"], ["blame", "fd-1", "--reason", "r"],
         ["file", "--title", "T"], ["not-ours", "--reason", "r"]]
    }

    func testAnUnknownStatusIsARefusalForEveryVerb() throws {
        for args in everyVerb {
            let t = try runArgs(args)
            answer(t, WireLandingReply(status: "somethingNewer", landings: [row(landing("queued", "Waiting"))]))
            XCTAssertEqual(code, 1, "\(args)")
            XCTAssertTrue(out.isEmpty, "\(args) printed \(out)")
            XCTAssertFalse(err.joined().isEmpty, "\(args)")
        }
    }

    // MARK: a socket that drops after the request

    private func dropAfterTheRequest(_ args: [String]) throws {
        let t = try runArgs(args)
        XCTAssertNotNil(asked(t))
        t.onDisconnect?(nil)
    }

    func testADropDuringAReadExits69() throws {
        for args in [["status"], ["log", "Parser"]] {
            try dropAfterTheRequest(args)
            XCTAssertEqual(code, 69, "\(args)")
            XCTAssertEqual(err, ["Flight Deck closed the connection. Try again."], "\(args)")
        }
    }

    func testADropDuringAChangeSaysItMayHaveHappened() throws {
        for args in [["retry", "Parser"], ["resolved"], ["blame", "fd-1", "--reason", "r"], ["file", "--title", "T"], ["not-ours", "--reason", "r"]] {
            try dropAfterTheRequest(args)
            XCTAssertEqual(code, 1, "\(args)")
            XCTAssertEqual(err, ["Flight Deck closed the connection before it answered, so this may or may not have happened. Run `flightdeck landing status` to see."], "\(args)")
        }
    }

    func testADropAfterTheAnswerChangesNothing() throws {
        let t = try run("retry", "Parser")
        answer(t, WireLandingReply(status: "ok", text: "Landing again."))
        t.onDisconnect?(nil)
        XCTAssertEqual(code, 0)
        XCTAssertTrue(err.isEmpty)
    }

    func testARefusalAsksForJSONToo() throws {
        let reply = WireLandingReply(status: "refused", text: "Nothing has stopped.")
        let t = try run("retry", "Parser", json: true)
        answer(t, reply)
        XCTAssertEqual(code, 1)
        XCTAssertEqual(out, [CLIOutput.json(reply)])
        XCTAssertEqual(err, ["Nothing has stopped."])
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
