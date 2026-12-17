import FleetKit
import XCTest

final class CLIArgumentsTests: XCTestCase {
    private func parse(_ s: String...) throws -> CLIInvocation { try CLIArguments.parse(s) }

    func testGlobalsAnywhere() throws {
        XCTAssertEqual(try parse("ls", "--json"), CLIInvocation(command: .ls(project: nil), json: true, socket: nil))
        XCTAssertEqual(try parse("--socket", "/s", "ls").socket, "/s")
    }
    /// `valueFlags` is a Set literal: a flag listed twice (two streams each adding `--token`) traps the first time any
    /// verb is parsed, so one parse that uses it is the guard.
    func testNoValueFlagIsListedTwice() {
        let dupes = Dictionary(grouping: CLIArguments.valueFlagList, by: { $0 }).filter { $0.value.count > 1 }.keys.sorted()
        XCTAssertEqual(dupes, [], "a flag listed twice in valueFlagList")
    }
    func testTheValueFlagTableBuilds() throws {
        let token = UUID()
        XCTAssertEqual(try parse("swarm", "start", "app", "--cap", "2", "--token", token.uuidString).command,
                       .swarm(.start(project: "app", intake: nil, cap: 2, poolCaps: nil, token: token)))
    }
    func testHelpHasOneFlightControlSectionAndEveryPageAndFamilyOnce() {
        XCTAssertEqual(CLIHelp.sections.filter { $0.title == "Flight Control" }.count, 1)
        let pages = CLIHelp.pages.map(\.name)
        XCTAssertEqual(pages.count, Set(pages).count, "a page listed twice: \(pages.filter { n in pages.filter { $0 == n }.count > 1 })")
        let families = CLIHelp.families.map(\.name)
        XCTAssertEqual(families.count, Set(families).count)
        XCTAssertFalse(CLIHelp.families.first { $0.name == "intake" }?.about.contains("Flight Deck itself") ?? true)
    }
    func testNoArgumentsIsHelp() throws { XCTAssertEqual(try CLIArguments.parse([]).command, .help()) }
    func testHelpForms() throws {
        XCTAssertEqual(try parse("--help").command, .help())
        XCTAssertEqual(try parse("help").command, .help())
        XCTAssertEqual(try parse("help", "send").command, .help(topic: "send"))
        XCTAssertEqual(try parse("send", "--help").command, .help(topic: "send"))
        XCTAssertEqual(try parse("send", "S", "-h").command, .help(topic: "send"))
        XCTAssertEqual(try parse("plan", "approve", "S", "--help").command, .help(topic: "plan approve"))
        XCTAssertEqual(try parse("plan", "--help").command, .help(topic: "plan"))
        XCTAssertEqual(try parse("help", "account", "ls").command, .help(topic: "account list"))
        XCTAssertEqual(try parse("run", "--on", "mini", "--help").command, .help(topic: "run"))
        XCTAssertThrowsError(try parse("help", "bogus"))
        XCTAssertThrowsError(try parse("bogus", "--help"))
    }
    /// Past `--`, `--help` is the delegated command's own flag, not a request for ours.
    func testHelpAfterLiteralIsArgv() throws {
        guard case .delegate(.run(let run)) = try parse("run", "--on", "mini", "--", "make", "--help").command else {
            return XCTFail("not a run")
        }
        XCTAssertEqual(run.command, ["make", "--help"])
        XCTAssertEqual(try parse("send", "S", "--", "-h").command, .send(session: "S", text: "-h"))
    }
    /// Every verb the parser takes has a page, and every page renders within 80 columns.
    func testEveryVerbHasAPage() {
        let verbs = ["ls", "tail", "wait", "send", "peer", "new", "close", "reopen", "rename", "read", "unread",
                     "collapse", "prompt", "answer", "abort", "plan approve", "plan reject", "plan annotate",
                     "timeline", "search", "open", "closed", "options", "raw", "intake run", "host ls",
                     "host info", "host prune", "infra up", "infra down", "infra ls", "infra doctor",
                     "infra extend", "account list", "account switch", "run", "exec", "up", "down", "restart",
                     "sync", "ps", "logs", "stop", "diff", "apply", "recipe ls", "recipe check", "recipe add",
                     "bug-report open", "bug-report status", "bug-report",
                     "bookmark add", "bookmark list", "bookmark remove", "bookmark",
                     "plan", "host", "infra", "account", "recipe", "intake", "canvas", "guide confirm-brief", "guide stage", "guide"]
        for verb in verbs {
            XCTAssertEqual(CLIHelp.topic(for: verb.components(separatedBy: " ")), verb)
            let text = CLIHelp.text(for: verb)
            XCTAssertTrue(text.hasPrefix("flightdeck \(verb) — "), verb)
            for line in text.components(separatedBy: "\n") where !line.hasPrefix("  flightdeck") {
                XCTAssertLessThanOrEqual(line.count, 80, "\(verb): \(line)")
            }
        }
        XCTAssertTrue(CLIHelp.text(for: nil).contains("Delegated runs:"))
    }
    func testParsesGuideConfirmBrief() throws {
        XCTAssertEqual(try parse("guide", "confirm-brief", "--project", "/p", "--wait").command,
                       .guideConfirmBrief(project: "/p", wait: true))
        XCTAssertEqual(try parse("guide", "confirm-brief", "--project", "/p").command,
                       .guideConfirmBrief(project: "/p", wait: false))
        for bad in [["guide"], ["guide", "bogus"], ["guide", "confirm-brief"], ["guide", "confirm-brief", "--project"],
                    ["guide", "confirm-brief", "--project", "/p", "--bogus"], ["guide", "confirm-brief", "/p", "--project", "/p"]] {
            XCTAssertThrowsError(try CLIArguments.parse(bad), "\(bad)")
        }
    }
    func testUsageHintNamesTheVerb() {
        XCTAssertEqual(CLIHelp.hint(for: ["send", "S"]),
                       ["usage:", "  flightdeck send S TEXT [--wait [--timeout D]]", "Run flightdeck help send for details."])
        XCTAssertEqual(CLIHelp.hint(for: ["bogus"]), ["Run flightdeck --help to see every command."])
    }
    func testTail() throws {
        XCTAssertEqual(try parse("tail", "--session", "self", "--since", "12", "--no-snapshot").command,
                       .tail(session: "self", since: 12, noSnapshot: true))
    }
    func testWaitNeedsFor() {
        XCTAssertThrowsError(try parse("wait", "abcd"))
        XCTAssertEqual(try? parse("wait", "abcd", "--for", "idle", "--timeout", "30").command,
                       .wait(session: "abcd", condition: "idle", timeout: 30))
    }
    func testSendJoinsNothingAndTakesOneText() throws {
        XCTAssertEqual(try parse("send", "self", "hello there").command, .send(session: "self", text: "hello there"))
        XCTAssertThrowsError(try parse("send", "self"))
    }
    func testAnswerForms() throws {
        XCTAssertEqual(try parse("answer", "s", "allow").command, .answer(session: "s", choice: .allow, call: nil))
        XCTAssertEqual(try parse("answer", "s", "[[0,1],[2]]", "--call", "c").command,
                       .answer(session: "s", choice: .selections([[0, 1], [2]]), call: "c"))
        XCTAssertThrowsError(try parse("answer", "s", "[[x]]"))
    }
    func testPlan() throws {
        XCTAssertEqual(try parse("plan", "reject", "s", "--feedback", "no").command,
                       .planResolve(session: "s", approve: false, feedback: "no"))
        XCTAssertEqual(try parse("plan", "annotate", "s", "note", "--block", "3").command,
                       .planAnnotate(session: "s", text: "note", block: 3))
    }
    func testTimelineAnchors() throws {
        XCTAssertEqual(try parse("timeline", "s").command, .timeline(session: "s", anchor: .latest, limit: 40))
        XCTAssertEqual(try parse("timeline", "s", "--before", "900", "--limit", "5").command,
                       .timeline(session: "s", anchor: .before(900), limit: 5))
    }
    func testReopenNeedsAFullUUID() { XCTAssertThrowsError(try parse("reopen", "abcd")) }
    func testMoveTakesASessionAndAProject() throws {
        XCTAssertEqual(try parse("move", "self", "quarry").command, .move(session: "self", project: "quarry"))
        XCTAssertThrowsError(try parse("move", "self"))
        XCTAssertThrowsError(try parse("move"))
    }
    func testUnknownVerbIsAUsageError() {
        XCTAssertThrowsError(try parse("frobnicate")) { XCTAssertTrue(($0 as? CLIUsageError)?.message.contains("frobnicate") == true) }
    }
    // MARK: Final-review fixes

    func testHostLs() throws { XCTAssertEqual(try parse("host", "ls").command, .hostList) }
    func testHostInfo() throws { XCTAssertEqual(try parse("host", "info", "mini").command, .hostInfo(name: "mini")) }
    func testHostInfoRequiresName() {
        XCTAssertEqual(usageMessage("host", "info"), "host info: missing host")
        XCTAssertEqual(usageMessage("host"), "host: missing subcommand")
        XCTAssertEqual(usageMessage("host", "rm", "mini"), #"host: unknown subcommand "rm""#)
        XCTAssertEqual(usageMessage("host", "ls", "mini"), #"unexpected argument "mini""#)
    }

    private func usageMessage(_ args: String...) -> String? {
        do { _ = try CLIArguments.parse(args); return nil }
        catch { return (error as? CLIUsageError)?.message }
    }

    /// The documented syntax. Read as two positionals, this sent `projectPath = "--project"`.
    func testOpenTakesTheDocumentedProjectFlag() throws {
        XCTAssertEqual(try parse("open", "conv-1", "--project", "/w/a").command,
                       .open(conversation: "conv-1", projectPath: "/w/a"))
        XCTAssertNotNil(usageMessage("open", UUID().uuidString), "--project is required")
    }

    func testOpenAcceptsCloudIDWithoutProject() throws {
        XCTAssertEqual(try parse("open", "cse_X").command, .open(conversation: "cse_X", projectPath: nil))
    }

    func testOpenLocalUUIDStillRequiresProject() {
        XCTAssertNotNil(usageMessage("open", "3F2504E0-4F89-41D3-9A0C-0305E82C3301"))
    }

    /// Only a `cse_` id is a cloud session. Any other id that is not a UUID is still a local
    /// conversation, and still needs --project.
    func testOpenNonUUIDNonCloudIDStillRequiresProject() {
        XCTAssertNotNil(usageMessage("open", "conv-1"), "--project is required")
        XCTAssertNotNil(usageMessage("open", "session_01abc"), "not cse_, so not a cloud id")
    }

    /// Every verb refuses what it did not consume, rather than silently dropping it.
    func testATrailingOperandIsAUsageErrorNamingIt() {
        XCTAssertEqual(usageMessage("close", "a", "b"), #"unexpected argument "b""#)
        XCTAssertEqual(usageMessage("ls", "a", "b"), #"unexpected argument "b""#)
        XCTAssertEqual(usageMessage("wait", "s", "--for", "idle", "extra"), #"unexpected argument "extra""#)
        XCTAssertEqual(usageMessage("plan", "approve", "s", "t"), #"unexpected argument "t""#)
        XCTAssertEqual(usageMessage("send", "s", "one", "two"), #"unexpected argument "two""#)
    }

    /// FleetService reads a nil on either side as a plain `+`, so a lone `--account` would
    /// silently open the default agent.
    func testAccountWithoutAgentIsAUsageError() throws {
        XCTAssertNotNil(usageMessage("new", "p", "--account", "1"))
        XCTAssertEqual(try parse("new", "p", "--agent", "codex").command,
                       .new(project: "p", agent: "codex", account: 0))
        XCTAssertEqual(try parse("new", "p", "--agent", "codex", "--account", "2").command,
                       .new(project: "p", agent: "codex", account: 2))
    }

    func testNewTakesAModelAndEffortForANamedAgentOnly() throws {
        XCTAssertEqual(try parse("new", "p", "--agent", "grok", "--model", "m", "--effort", "low").command,
                       .new(project: "p", agent: "grok", account: 0, model: "m", effort: "low"))
        XCTAssertNotNil(usageMessage("new", "p", "--model", "m"))
        XCTAssertNotNil(usageMessage("new", "p", "--effort", "low"))
    }

    func testNewTakesAWorktreeAndABaseThatNeedsIt() throws {
        XCTAssertEqual(try parse("new", "p", "--worktree", "job").command,
                       .new(project: "p", agent: nil, account: nil, worktree: "job"))
        XCTAssertEqual(try parse("new", "p", "--worktree", "job", "--base", "origin/main").command,
                       .new(project: "p", agent: nil, account: nil, worktree: "job", base: "origin/main"))
        // Combines with the agent flags exactly as a plain `new` does.
        XCTAssertEqual(try parse("new", "p", "--agent", "codex", "--model", "m", "--worktree", "job").command,
                       .new(project: "p", agent: "codex", account: 0, model: "m", worktree: "job"))
        // A base with no worktree to branch would be ignored, and the caller would believe it was not.
        XCTAssertEqual(usageMessage("new", "p", "--base", "main"), "new: --base needs --worktree")
        XCTAssertNotNil(usageMessage("new", "p", "--worktree"))
    }

    func testInterruptNamesOneSession() throws {
        XCTAssertEqual(try parse("interrupt", "s").command, .interrupt(session: "s"))
        XCTAssertNotNil(usageMessage("interrupt"))
    }

    func testWaitForTakesOnlyARealCondition() {
        XCTAssertNotNil(usageMessage("wait", "s", "--for", "idel"))
        for condition in ["idle", "busy", "waiting", "gone"] {
            XCTAssertNil(usageMessage("wait", "s", "--for", condition), condition)
        }
    }

    /// `--json` is a global stripped from any position, so without `--` it can never be text.
    func testDoubleDashEndsOptions() throws {
        let parsed = try parse("send", "s", "--", "--json")
        XCTAssertEqual(parsed.command, .send(session: "s", text: "--json"))
        XCTAssertFalse(parsed.json)
        XCTAssertEqual(try parse("rename", "s", "--", "--socket").command, .rename("s", title: "--socket"))
    }

    private let input = CLIInputs.MessageSource(
        readFile: { path in
            guard path == "/m.txt" else { throw CLIUsageError("--file: cannot read \(path)") }
            return "a \"quoted\" $(thing)\nsecond\n"
        },
        readStdin: { "piped\n" })
    private func parse(with input: CLIInputs.MessageSource, _ s: String...) throws -> CLIInvocation {
        try CLIArguments.parse(s, input: input)
    }

    func testTimeoutAcceptsDurationsOnWaitAndSend() throws {
        for (raw, secs) in [("90", 90), ("90s", 90), ("2m", 120), ("1h", 3600), ("1m30s", 90)] {
            XCTAssertEqual(try parse("wait", "abcd", "--for", "idle", "--timeout", raw).command,
                           .wait(session: "abcd", condition: "idle", timeout: TimeInterval(secs)), raw)
            XCTAssertEqual(try parse("send", "s", "hi", "--wait", "--timeout", raw).command,
                           .send(session: "s", text: "hi", wait: true, timeout: TimeInterval(secs)), raw)
        }
        XCTAssertEqual(try parse("wait", "r7", "--timeout", "2m").command, .delegate(.wait(run: "r7", timeout: 120, from: nil)))
        XCTAssertEqual(usageMessage("wait", "abcd", "--for", "idle", "--timeout", "soon")?.contains("1m30s"), true)
        XCTAssertNotNil(usageMessage("send", "s", "hi", "--wait", "--timeout", "1s1m"))
        XCTAssertEqual(usageMessage("tail", "--since", "5s")?.contains("expects a number"), true, "other int flags unchanged")
    }
    func testSendTextFromFileOrStdin() throws {
        XCTAssertEqual(try parse(with: input, "send", "S", "--file", "/m.txt").command,
                       .send(session: "S", text: "a \"quoted\" $(thing)\nsecond"))
        XCTAssertEqual(try parse(with: input, "send", "S", "--wait", "--file", "/m.txt").command,
                       .send(session: "S", text: "a \"quoted\" $(thing)\nsecond", wait: true))
        XCTAssertEqual(try parse(with: input, "send", "S", "-").command, .send(session: "S", text: "piped"))
        XCTAssertEqual(try parse(with: input, "send", "S", "--", "-").command, .send(session: "S", text: "-"))
        XCTAssertEqual(try parse(with: input, "send", "S", "--", "- fix it").command, .send(session: "S", text: "- fix it"))
    }
    func testSendTextSourceIsExactlyOne() {
        XCTAssertThrowsError(try parse(with: input, "send", "S", "hi", "--file", "/m.txt"))
        XCTAssertThrowsError(try parse(with: input, "send", "S", "-", "--file", "/m.txt"))
        XCTAssertThrowsError(try parse(with: input, "send", "S", "--file", "/missing"))
        XCTAssertThrowsError(try parse(with: input, "send", "S"))
        XCTAssertThrowsError(try parse(with: input, "send", "S", "--file"))
    }

    func testSendWaitAndItsTimeout() {
        XCTAssertNil(usageMessage("send", "s", "hi", "--wait", "--timeout", "60"))
        XCTAssertNotNil(usageMessage("send", "s", "hi", "--timeout", "60"), "--timeout needs --wait")
        // Flag-shaped text is refused rather than typed into the agent; `--` is the way to send it.
        XCTAssertNotNil(usageMessage("send", "s", "--wait"))
        XCTAssertEqual(try? parse("send", "s", "--", "--wait").command, .send(session: "s", text: "--wait"))
        XCTAssertEqual(try? parse("send", "s", "hi", "--wait", "--timeout", "60").command,
                       .send(session: "s", text: "hi", wait: true, timeout: 60))
    }
    // MARK: Flags anywhere before `--`

    /// A verb's flags may come before or after its operands, and `--` ends flag parsing — so
    /// text starting with `-` combines with any flag instead of excluding them all.
    func testSendFlagsMayComeBeforeOrAfterTheTextAndDoubleDashEndsThem() throws {
        XCTAssertEqual(try parse("send", "S", "--wait", "--", "- fix the tests").command,
                       .send(session: "S", text: "- fix the tests", wait: true))
        XCTAssertEqual(try parse("send", "S", "text", "--wait").command,
                       .send(session: "S", text: "text", wait: true))
        XCTAssertEqual(try parse("send", "S", "--wait", "text").command,
                       .send(session: "S", text: "text", wait: true))
        XCTAssertEqual(try parse("send", "S", "--", "--json").command,
                       .send(session: "S", text: "--json"))
        XCTAssertEqual(try parse("send", "S", "--timeout", "5", "--wait", "--", "-x").command,
                       .send(session: "S", text: "-x", wait: true, timeout: 5))
    }

    func testOtherVerbsTakeFlagsWithADashLedOperandAfterDoubleDash() throws {
        XCTAssertEqual(try parse("search", "--limit", "5", "--", "-x").command, .search(query: "-x", limit: 5))
        XCTAssertEqual(try parse("plan", "annotate", "S", "--block", "3", "--", "- note").command,
                       .planAnnotate(session: "S", text: "- note", block: 3))
        XCTAssertEqual(try parse("timeline", "--before", "-1", "--", "-s").command,
                       .timeline(session: "-s", anchor: .before(-1), limit: 40))
        XCTAssertEqual(try parse("ls", "--project", "P").command, .ls(project: "P"))
        XCTAssertEqual(try parse("ls", "P").command, .ls(project: "P"))
    }

    /// An unknown flag before `--` is never read as text: it would be typed into an agent.
    func testAnUnknownFlagBeforeDoubleDashIsStillAUsageError() {
        let message = usageMessage("send", "S", "-x")
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.contains(#"flightdeck send S --wait -- "- text""#) == true,
                      "the hint names a form that works: \(message ?? "nil")")
        XCTAssertNotNil(usageMessage("send", "S", "hi", "--bogus"))
        // main.swift prints "flightdeck: " before every usage message, so the message must
        // name the verb, never the program a second time.
        for verb in ["close", "read", "raw"] {
            let printed = "flightdeck: " + (usageMessage(verb, "S", "--bogus") ?? "")
            XCTAssertTrue(printed.hasPrefix("flightdeck: \(verb): "), printed)
            XCTAssertTrue(printed.contains(#"unknown flag "--bogus""#), printed)
            XCTAssertFalse(printed.contains("flightdeck: flightdeck"), printed)
        }
        XCTAssertNotNil(usageMessage("search", "--limit", "--", "5"), "a flag's value never comes from past --")
    }

    // MARK: infra

    func testInfraVerbs() throws {
        XCTAssertEqual(try parse("infra", "up", "gpu").command, .infra(.up(name: "gpu")))
        XCTAssertEqual(try parse("infra", "down", "gpu").command, .infra(.down(name: "gpu", orphan: nil)))
        XCTAssertEqual(try parse("infra", "down", "--orphan", "instance:i-0dead").command,
                       .infra(.down(name: nil, orphan: "instance:i-0dead")))
        XCTAssertEqual(try parse("infra", "ls").command, .infra(.ls(orphans: false)))
        XCTAssertEqual(try parse("infra", "ls", "--orphans").command, .infra(.ls(orphans: true)))
        XCTAssertEqual(try parse("infra", "doctor").command, .infra(.doctor))
        XCTAssertEqual(try parse("infra", "extend", "gpu", "1h").command, .infra(.extend(name: "gpu", by: "1h")))
        XCTAssertTrue(try parse("infra", "ls", "--json").json)
    }

    func testInfraRefusals() {
        XCTAssertEqual(usageMessage("infra", "extend", "gpu", "forever"),
                       #"infra extend: duration must be like 30m, 1h or 1h30m, got "forever""#)
        XCTAssertEqual(usageMessage("infra", "up"), "infra up: missing machine name")
        XCTAssertNotNil(usageMessage("infra"))
        XCTAssertNotNil(usageMessage("infra", "nuke", "gpu"))
        XCTAssertNotNil(usageMessage("infra", "down"), "a name or an orphan")
        XCTAssertNotNil(usageMessage("infra", "down", "gpu", "--orphan", "instance:i-1"), "not both")
        XCTAssertNotNil(usageMessage("infra", "ls", "--bogus"))
    }

    /// The CLI parses the duration; the wire carries seconds, and `down --orphan` an empty name.
    func testInfraRequests() {
        XCTAssertEqual(InfraCommand.extend(name: "gpu", by: "1h30m").request(cwd: "/r"), .extend(name: "gpu", seconds: 5400))
        XCTAssertEqual(InfraCommand.down(name: nil, orphan: "firewall:fd-gpu").request(cwd: "/r"),
                       .down(name: "", orphanID: "firewall:fd-gpu"))
        XCTAssertEqual(InfraCommand.up(name: "gpu").request(cwd: "/r"), .up(name: "gpu", cwd: "/r"))
    }
}
