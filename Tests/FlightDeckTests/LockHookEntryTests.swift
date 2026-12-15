import FleetKit
import IntakeKit
import XCTest

/// The built `flightdeck` as the agents' edit hook and git's commit guard run it, against a real
/// control socket. Every way it can fail must let the work go on, quickly: the hook runs before
/// every edit of every agent, and the guard before every commit.
@MainActor
final class LockHookEntryTests: XCTestCase {
    private var rig: LockCLIRig!

    override func setUp() async throws {
        rig = try LockCLIRig()
        // The first run of a freshly built binary pays for its signature check.
        _ = try await rig.flightdeck(["--help"])
    }
    override func tearDown() async throws { rig.remove() }

    private let thread = "01a1d10f-3644-7493-8c95-bf1c5a263e6b"
    private let held = WireLockReply(status: "held", text: "Flight Deck: a.txt is being edited by X.\nDo one of these:")
    private static let agents = ["claude", "codex", "grok", "gemini"]

    private func payload(_ agent: String) -> Data {
        let path = rig.repo.path + "/a.txt"
        let text = switch agent {
        case "codex": #"{"session_id":"\#(thread)","cwd":"\#(rig.repo.path)","tool_name":"apply_patch","tool_input":{"command":"*** Begin Patch\n*** Update File: a.txt\n@@\n-1\n+2\n*** End Patch"}}"#
        case "grok": #"{"cwd":"\#(rig.repo.path)","toolName":"search_replace","toolInput":{"file_path":"\#(path)"}}"#
        case "gemini": #"{"cwd":"\#(rig.repo.path)","toolCall":{"name":"edit_file","args":{"Path":"\#(path)"}}}"#
        default: #"{"cwd":"\#(rig.repo.path)","tool_name":"Edit","tool_input":{"file_path":"\#(path)"}}"#
        }
        return Data(text.utf8)
    }

    private func edit(_ agent: String = "claude", stdin: LockCLIRig.Input? = nil, environment: [String: String] = [:]) async throws -> LockCLIRig.Run {
        try await rig.flightdeck(["lock", "edit-hook", "--agent", agent, "--socket", rig.socket],
                                 stdin: stdin ?? .data(payload(agent)), environment: environment)
    }

    private func assertAllowed(_ run: LockCLIRig.Run, _ what: String = "", within seconds: Double = 2.5, line: UInt = #line) {
        XCTAssertEqual(run.status, 0, what, line: line)
        XCTAssertEqual(run.stdout, "", what, line: line)
        XCTAssertEqual(run.stderr, "", what, line: line)
        XCTAssertLessThan(run.seconds, seconds, what, line: line)
    }

    // MARK: The edit hook, answered

    func testAHeldFileIsDeniedToEachAgentInItsOwnWords() async throws {
        rig.reply = held
        try await rig.start()
        for agent in Self.agents {
            let run = try await edit(agent)
            let expected = EditHook.deny(agent: try XCTUnwrap(EditHook.Agent(rawValue: agent)), reason: try XCTUnwrap(held.text))
            XCTAssertEqual(run.status, expected.exitCode, agent)
            XCTAssertEqual(run.stdout, expected.stdout.isEmpty ? "" : expected.stdout + "\n", agent)
            XCTAssertEqual(run.stderr, expected.stderr.isEmpty ? "" : expected.stderr + "\n", agent)
            XCTAssertEqual(rig.requests.last, WireLockRequest(op: "edit", paths: [rig.repo.path + "/a.txt"]), agent)
        }
        XCTAssertFalse(rig.markerExists)
    }

    func testEveryOtherAnswerAllowsTheEdit() async throws {
        try await rig.start()
        for status in ["ok", "unmanaged", "deadlock", "", "brand_new"] {
            rig.reply = WireLockReply(status: status, text: "Some text.")
            for agent in Self.agents { assertAllowed(try await edit(agent), "\(agent) \(status)") }
        }
        for code in ["unsupported", "not_implemented", "out_of_scope"] {
            rig.error = code
            for agent in Self.agents { assertAllowed(try await edit(agent), "\(agent) \(code)") }
        }
        XCTAssertFalse(rig.markerExists, "an answer is not a miss")
    }

    /// Codex runs hooks in a shared process whose environment names whichever tab started it.
    func testCodexPresentsThePayloadsThreadAndNoToken() async throws {
        try await rig.start()
        let environment = ["FLIGHT_DECK_CALLER": "someone-elses-token", "FLIGHT_DECK_SESSION_ID": UUID().uuidString,
                           "CODEX_THREAD_ID": UUID().uuidString]
        assertAllowed(try await edit("codex", environment: environment))
        XCTAssertEqual(rig.callers, ["#codex-thread=\(thread)"])
        assertAllowed(try await edit("claude", environment: ["FLIGHT_DECK_CALLER": "my-token"]))
        XCTAssertEqual(rig.callers.last, "my-token")
    }

    func testACodexPayloadWithNoThreadAsksNothing() async throws {
        rig.reply = held
        try await rig.start()
        for session in ["", "not-a-thread"] {
            let patch = #"{"session_id":"\#(session)","cwd":"/r","tool_name":"apply_patch","tool_input":{"command":"*** Update File: a"}}"#
            assertAllowed(try await edit("codex", stdin: .data(Data(patch.utf8)), environment: ["FLIGHT_DECK_CALLER": "t"]))
        }
        XCTAssertEqual(rig.requests, [])
    }

    // MARK: The edit hook, not answered

    func testABusyAppAllowsTheEditWithinTwoSeconds() async throws {
        rig.reply = nil
        try await rig.start()
        let run = try await edit()
        assertAllowed(run, within: 2.5)
        XCTAssertEqual(rig.requests.count, 1)
        XCTAssertGreaterThan(run.seconds, 1.5, "it waited for an answer")
        XCTAssertTrue(rig.markerExists)
    }

    func testAfterAMissTheNextEditDoesNotWait() async throws {
        rig.reply = nil
        try await rig.start()
        _ = try await edit()
        for agent in Self.agents { assertAllowed(try await edit(agent), agent, within: 0.5) }
        XCTAssertEqual(rig.requests.count, 1, "and the app is left alone")
        assertAllowed(try await edit(stdin: .neverEnds(payload("claude"))), "stdin never ends", within: 0.5)
    }

    func testAMissIsForgottenAfterThirtySeconds() async throws {
        rig.reply = held
        try await rig.start()
        try rig.mark(secondsAgo: 5)
        assertAllowed(try await edit(), within: 0.5)
        for age: Double in [31, -60] {
            try rig.mark(secondsAgo: age)
            let run = try await edit()
            XCTAssertTrue(run.stdout.contains("deny"), "marked \(age) s ago: \(run)")
        }
    }

    func testAnotherMissStartsTheThirtySecondsAgain() async throws {
        rig.reply = nil
        try await rig.start()
        try rig.mark(secondsAgo: 31)
        _ = try await edit()
        XCTAssertEqual(rig.requests.count, 1)
        assertAllowed(try await edit(), within: 0.5)
        XCTAssertEqual(rig.requests.count, 1)
    }

    func testNoAppAllowsAtOnce() async throws {
        for agent in Self.agents { assertAllowed(try await edit(agent), agent, within: 0.5) }
        XCTAssertFalse(rig.markerExists, "no app is no miss: the next edit asks the app that comes back")
        assertAllowed(try await rig.flightdeck(["lock", "edit-hook", "--agent", "claude", "--socket", "/" + String(repeating: "x", count: 200)],
                                               stdin: .data(payload("claude"))), "a path no socket can have", within: 0.5)
    }

    /// The app crashed: its socket's file is there, and nothing listens on it.
    func testADeadSocketAllowsAtOnce() async throws {
        try rig.leaveADeadSocket()
        assertAllowed(try await edit(), within: 0.5)
    }

    /// The agent's sandbox refuses the connection: the app may be up, but this agent can never ask.
    func testASandboxThatBlocksTheSocketAllowsAtOnce() async throws {
        rig.reply = held
        try await rig.start()
        try stage()
        let hook = ["lock", "edit-hook", "--agent", "claude", "--socket", rig.socket]
        let guardArguments = ["lock", "check", "--staged", "--socket", rig.socket]
        let sandbox = ["-p", "(version 1)(allow default)(deny network*)", LockCLIRig.cli]
        assertAllowed(try await rig.run("/usr/bin/sandbox-exec", sandbox + hook, stdin: .data(payload("claude"))), "EPERM", within: 1)
        let eperm = try await rig.run("/usr/bin/sandbox-exec", sandbox + guardArguments, cwd: rig.repo, environment: ["FLIGHT_DECK_SWARM": "1"])
        assertAllowed(eperm, "EPERM", within: 2)
        XCTAssertEqual(chmod(rig.socket, 0), 0)
        assertAllowed(try await edit(), "EACCES", within: 1)
        assertAllowed(try await check(swarm: true), "EACCES", within: 2)
        XCTAssertEqual(rig.requests, [])
    }

    /// Whatever is where the marker goes, a miss replaces it: it writes through no link and waits on no pipe.
    func testAMissWritesThroughNothing() async throws {
        rig.reply = nil
        try await rig.start()
        let victim = rig.root.appendingPathComponent("victim")
        try Data("mine".utf8).write(to: victim)
        for plant in [{ XCTAssertEqual(symlink(victim.path, self.rig.marker.path), 0) }, { XCTAssertEqual(mkfifo(self.rig.marker.path, 0o600), 0) }] {
            try FileManager.default.createDirectory(at: rig.marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: rig.marker)
            plant()
            assertAllowed(try await edit(), within: 2.5)
            let type = try FileManager.default.attributesOfItem(atPath: rig.marker.path)[.type] as? FileAttributeType
            XCTAssertEqual(type, .typeRegular)
            XCTAssertEqual(try Data(contentsOf: victim), Data("mine".utf8))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: rig.marker.deletingLastPathComponent().path), ["edit-hook-slow"])
        }
    }

    // MARK: The edit hook, through its script

    /// The whole way: the app's own words, the built CLI and the script every agent's hook names.
    func testTheRealScriptPassesOnEachAgentsDenialAndNothingElse() async throws {
        try await rig.start()
        let script = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "ClaudePlugin", withExtension: nil))
            .appendingPathComponent("scripts/lock-edit.sh").path
        func through(_ agent: String) async throws -> LockCLIRig.Run {
            let tab = ["AGENT_NAME": "BlueLake", "FLIGHTDECK_CLI": LockCLIRig.cli, "FLIGHT_DECK_CONTROL_SOCKET": rig.socket]
            return try await rig.run(script, agent == "codex" ? ["codex", LockCLIRig.cli, rig.socket] : [agent],
                                     stdin: .data(payload(agent)), environment: agent == "codex" ? [:] : tab)
        }
        let entry = LockEntry(resource: "web/it's \"a\".txt", mode: .exclusive,
                              holder: LockHolder(session: UUID(), agentName: "CopperDuck", task: "t1", lane: "main"),
                              since: Date(), touchedAt: Date(), sawDirty: false, byHand: false)
        let denied = LockText.denied(entry)
        for (reply, said) in [(WireLockReply(status: "held", text: denied), denied),
                              (WireLockReply(status: "held", text: "Not its usual words."), "Flight Deck: Not its usual words."),
                              (WireLockReply(status: "held"), "Flight Deck: another agent is editing this file.")] {
            rig.reply = reply
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let quoted = String(decoding: try encoder.encode(said), as: UTF8.self)
            let json = #"{"decision":"deny","reason":\#(quoted)}"# + "\n"
            let claude = #"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":\#(quoted)}}"# + "\n"
            for (agent, status, stdout, stderr) in [("claude", Int32(0), claude, ""), ("grok", 0, json, ""), ("gemini", 0, json, ""), ("codex", 2, "", said + "\n")] {
                let run = try await through(agent)
                XCTAssertEqual(run.status, status, agent)
                XCTAssertEqual(run.stdout, stdout, agent)
                XCTAssertEqual(run.stderr, stderr, agent)
            }
        }
        XCTAssertEqual(rig.requests.count, 12)
        rig.reply = WireLockReply(status: "ok")
        for agent in Self.agents { assertAllowed(try await through(agent), agent) }
        XCTAssertEqual(rig.requests.count, 16)
    }

    // MARK: lock wait

    private func wait(timeout: Int) async throws -> LockCLIRig.Run {
        try await rig.flightdeck(["lock", "wait", "a.txt", "--timeout", "\(timeout)", "--socket", rig.socket], cwd: rig.repo)
    }

    func testAWaitOutlivesAnAppThatIsDownForThreeSeconds() async throws {
        let rig = self.rig!
        rig.reply = held
        try await rig.start()
        let swap = Task { @MainActor in
            try await Task.sleep(nanoseconds: 1_000_000_000)
            XCTAssertGreaterThan(rig.requests.count, 0)
            rig.stop()
            try await Task.sleep(nanoseconds: 3_000_000_000)
            let lock = WireLock(path: "a.txt", agent: "X", mode: "exclusive", since: Date(), project: rig.repo.path)
            rig.reply = WireLockReply(status: "ok", locks: [lock])
            try await rig.start()
        }
        let run = try await wait(timeout: 15)
        try await swap.value
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(run.stdout, "a.txt is yours to edit.\n")
        XCTAssertEqual(run.stderr, "")
        XCTAssertLessThan(run.seconds, 8)
    }

    func testAWaitWhoseAppNeverComesBackSaysSo() async throws {
        let rig = self.rig!
        rig.reply = held
        try await rig.start()
        let stop = Task { @MainActor in
            try await Task.sleep(nanoseconds: 1_000_000_000)
            rig.stop()
        }
        let run = try await wait(timeout: 4)
        try await stop.value
        XCTAssertEqual(run.status, 1)
        XCTAssertEqual(run.stderr, "Waited 4 s. Flight Deck is not running.\n")
    }

    // MARK: The edit hook, misused

    func testAnythingItCannotReadIsAllowedAtOnce() async throws {
        rig.reply = held
        try await rig.start()
        for junk in ["", "not json", "{}", "[]", #"{"tool_name":"Bash","tool_input":{"command":"rm a.txt"}}"#] {
            for agent in Self.agents { assertAllowed(try await edit(agent, stdin: .data(Data(junk.utf8))), "\(agent) \(junk)", within: 0.5) }
        }
        XCTAssertEqual(rig.requests, [])
    }

    /// For codex exit 2 is a denial, and it is also what a bad command line exits with.
    func testABadCommandLineIsAllowed() async throws {
        for arguments in [[], ["--agent"], ["--agent", "opencode"], ["--agent", "codex", "--bogus"], ["--agent", "codex", "extra"],
                          ["--help"], ["--socket"], ["--agent", "codex", "--socket", ""]] {
            let run = try await rig.flightdeck(["lock", "edit-hook"] + arguments, stdin: .data(payload("codex")),
                                               environment: ["FLIGHT_DECK_CONTROL_SOCKET": rig.socket])
            assertAllowed(run, "\(arguments)", within: 0.5)
        }
    }

    func testAHugePayloadIsReadToItsEndAndAllowed() async throws {
        rig.reply = held
        try await rig.start()
        let content = String(repeating: "x", count: 20_000_000)
        let payload = #"{"cwd":"/r","tool_name":"Write","tool_input":{"file_path":"/r/a.txt","content":"\#(content)"}}"#
        let run = try await edit("claude", stdin: .data(Data(payload.utf8)))
        assertAllowed(run)
        XCTAssertTrue(run.tookAllInput, "an agent must never meet a closed pipe")
    }

    func testAnOrdinaryLargeFileIsStillAskedAbout() async throws {
        rig.reply = held
        try await rig.start()
        let content = String(repeating: "x", count: 1_000_000)
        let payload = #"{"cwd":"/r","tool_name":"Write","tool_input":{"file_path":"/r/a.txt","content":"\#(content)"}}"#
        let run = try await edit("claude", stdin: .data(Data(payload.utf8)))
        XCTAssertTrue(run.stdout.contains("deny"), run.stdout)
    }

    func testStdinThatIsClosedOrNeverEndsIsAllowed() async throws {
        rig.reply = held
        try await rig.start()
        assertAllowed(try await edit(stdin: .closed), "closed")
        assertAllowed(try await edit(stdin: .neverEnds(payload("claude"))), "never ends")
        XCTAssertFalse(rig.markerExists, "the app is not at fault, so other agents keep asking it")
    }

    // MARK: The guard

    private func check(swarm: Bool, in directory: URL? = nil) async throws -> LockCLIRig.Run {
        try await rig.flightdeck(["lock", "check", "--staged", "--socket", rig.socket], cwd: directory ?? rig.repo,
                                 environment: swarm ? ["FLIGHT_DECK_SWARM": "1"] : [:])
    }

    private func stage() throws {
        try rig.write("a.txt", "1")
        try rig.git("add", "a.txt")
    }

    /// The marker stays in a tab for as long as it is open, so it alone refuses nothing.
    func testWithNoAppACommitIsRefusedOnlyWhereASwarmIsLive() async throws {
        try stage()
        let other = rig.root.appendingPathComponent("elsewhere").path
        let allowed: [(String, String?)] = [
            ("no file", nil), ("empty", ""), ("not JSON", "\(rig.repo.path)\n"), ("a list", #"["\#(rig.repo.path)"]"#),
            ("another version", #"{"v":2,"checkouts":["\#(rig.repo.path)"]}"#), ("no version", #"{"checkouts":["\#(rig.repo.path)"]}"#),
            ("not paths", #"{"v":1,"checkouts":[1]}"#), ("none", #"{"v":1,"checkouts":[]}"#),
            ("another checkout", #"{"v":1,"checkouts":["\#(other)"]}"#), ("a folder in it", #"{"v":1,"checkouts":["\#(rig.repo.path)/sub"]}"#),
        ]
        for (what, text) in allowed {
            try rig.live(text)
            let run = try await check(swarm: true)
            XCTAssertEqual(run.status, 0, what)
            XCTAssertEqual(run.stderr, "", what)
            XCTAssertLessThan(run.seconds, 2, "\(what): and nothing is waited for")
        }
        try rig.live(nil)
        XCTAssertEqual(mkfifo(rig.liveFile.path, 0o600), 0)
        let pipe = try await check(swarm: true)
        XCTAssertEqual(pipe.status, 0)
        XCTAssertLessThan(pipe.seconds, 2, "a pipe is not read")
        try rig.live(#"{"v":1,"checkouts":["\#(rig.repo.path)"]}"#)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: rig.liveFile.path)
        let unreadable = try await check(swarm: true)
        XCTAssertEqual(unreadable.status, 0, "unreadable")
    }

    /// A lane's worktree is a checkout of its own, to the app and in the file it leaves.
    func testACommitInALaneIsRefusedWhereThatLaneIsLive() async throws {
        try rig.commit(["base.txt": "1"])
        let folder = rig.root.appendingPathComponent("repo.fc", isDirectory: true)
        let lane = folder.appendingPathComponent("search", isDirectory: true), landing = folder.appendingPathComponent("_landing", isDirectory: true)
        try rig.git("worktree", "add", "-q", "-b", "fc/search", lane.path)
        try rig.git("worktree", "add", "-q", "--detach", landing.path)
        func commit(in checkout: URL) async throws -> LockCLIRig.Run {
            try Data("1".utf8).write(to: checkout.appendingPathComponent("a.txt"))
            try rig.git("-C", checkout.path, "add", "a.txt")
            return try await rig.flightdeck(["lock", "check", "--staged", "--socket", rig.socket], cwd: checkout,
                                            environment: ["FLIGHT_DECK_SWARM": "1"])
        }
        try rig.live()
        let unlisted = try await commit(in: lane)
        XCTAssertEqual(unlisted.status, 0)
        try rig.live(#"{"v":1,"checkouts":["\#(rig.repo.path)","\#(lane.path)"]}"#)
        rig.error = "failed"                                  // there, and cannot say: refused at once
        try await rig.start()
        let refused = try await commit(in: lane), landed = try await commit(in: landing)
        XCTAssertEqual([refused.status, landed.status], [1, 0])
        XCTAssertEqual(rig.requests.map(\.checkout), [lane.path, landing.path])
    }

    /// Turn Off, while a commit waits for the app to come back.
    func testACommitStopsWaitingOnceItsSwarmIsOver() async throws {
        try stage()
        try rig.live()
        let rig = self.rig!
        let over = Task { @MainActor in
            try await Task.sleep(nanoseconds: 3_000_000_000)
            try rig.live(nil)
        }
        let run = try await check(swarm: true)
        try await over.value
        XCTAssertEqual(run.status, 0)
        XCTAssertGreaterThan(run.seconds, 2)
        XCTAssertLessThan(run.seconds, 8)
    }

    /// codex runs every tab's commands in one process, which can have the marker of the tab that
    /// started it. So in a codex command the marker says nothing: a hand-run tab has it too.
    func testACodexCommitIsNeverRefusedForAnAppThatIsAway() async throws {
        try stage()
        try rig.live()
        func commit(_ codex: Bool) async throws -> LockCLIRig.Run {
            var environment = ["FLIGHT_DECK_SWARM": "1"]
            environment["CODEX_THREAD_ID"] = codex ? thread : nil
            return try await rig.flightdeck(["lock", "check", "--staged", "--socket", rig.socket], cwd: rig.repo, environment: environment)
        }
        let codex = try await commit(true)
        XCTAssertEqual(codex.status, 0)
        XCTAssertEqual(codex.stderr, "")
        XCTAssertLessThan(codex.seconds, 2, "and nothing is waited for")
        let other = try await commit(false)
        XCTAssertEqual(other.status, 1)
        XCTAssertGreaterThan(other.seconds, 19)

        rig.error = "failed"
        try await rig.start()
        let confused = try await commit(true)
        XCTAssertEqual(confused.status, 0, "nor for one that cannot say")
        rig.error = nil
        rig.reply = held
        let refused = try await commit(true)
        XCTAssertEqual(refused.status, 1, "one that answers decides as ever")
    }

    /// However the checkout is spelled: here, through a link.
    func testALiveCheckoutIsKnownByItsRealPath() async throws {
        try stage()
        try rig.live(#"{"v":1,"checkouts":["\#(rig.repo.path.replacingOccurrences(of: "/private/tmp", with: "/tmp"))"]}"#)
        rig.error = "failed"
        try await rig.start()
        let run = try await check(swarm: true)
        XCTAssertEqual(run.status, 1)
    }

    func testOnlyAHeldFileRefusesTheCommit() async throws {
        try stage()
        rig.reply = held
        try await rig.start()
        let run = try await check(swarm: false)
        XCTAssertEqual(run.status, 1)
        XCTAssertEqual(run.stderr, try XCTUnwrap(held.text) + "\n")
        XCTAssertEqual(rig.requests, [WireLockRequest(op: "check", paths: ["a.txt"], checkout: rig.repo.path)])
        for status in ["ok", "unmanaged", "brand_new"] {
            rig.reply = WireLockReply(status: status)
            let allowed = try await check(swarm: true)
            XCTAssertEqual(allowed.status, 0, status)
        }
    }

    /// With nowhere to say why, it still refuses.
    func testARefusalWithStderrClosedIsStillARefusal() async throws {
        try stage()
        rig.reply = held
        try await rig.start()
        let arguments = [LockCLIRig.cli, "lock", "check", "--staged", "--socket", rig.socket]
        for close in ["2>&-", "2</dev/null", "2>&1 | true; exit ${PIPESTATUS[0]}"] {
            let script = close.contains("|") ? #""$@" \#(close)"# : #"exec "$@" \#(close)"#
            let run = try await rig.run("/bin/bash", ["-c", script, "bash"] + arguments, cwd: rig.repo)
            XCTAssertEqual(run.status, 1, close)
        }
    }

    /// One deadline for the whole question, however many parts it is asked in.
    func testAHugeCommitHasOneDeadline() async throws {
        try rig.live()
        let name = String(repeating: "n", count: 200)
        try rig.stageMany((0..<8_000).map { "\(name)-\($0).txt" })
        rig.delay = 4
        try await rig.start()
        let run = try await check(swarm: true)
        XCTAssertGreaterThan(rig.requests.count, 1)
        XCTAssertEqual(run.status, 1)
        XCTAssertEqual(run.stderr, LockText.unreachable + "\n")
        XCTAssertLessThan(run.seconds, 12)

        rig.delay = 0
        rig.reset()
        let quick = try await check(swarm: true)
        XCTAssertEqual(quick.status, 0)
        XCTAssertEqual(rig.requests.flatMap(\.paths).count, 8_000, "and every file is asked about")
    }

    func testACommitOfNothingAsksNothing() async throws {
        let run = try await check(swarm: true)
        XCTAssertEqual(run.status, 0, "and there is no app to ask")
        XCTAssertLessThan(run.seconds, 2)
    }

    func testTheGuardWithNoAppRefusesOnlyASwarmTab() async throws {
        try stage()
        try rig.live()
        let tab = try await check(swarm: false)
        XCTAssertEqual(tab.status, 0)
        XCTAssertEqual(tab.stderr, "")
        XCTAssertLessThan(tab.seconds, 2, "a person's commit does not wait")
        let swarm = try await check(swarm: true)
        XCTAssertEqual(swarm.status, 1)
        XCTAssertEqual(swarm.stderr, LockText.unreachable + "\n")
        XCTAssertGreaterThan(swarm.seconds, 19, "it waited out a possible swap")
        XCTAssertLessThan(swarm.seconds, 23)
    }

    func testTheGuardWaitsOutASwap() async throws {
        try stage()
        try rig.live()
        let rig = self.rig!
        let starting = Task { @MainActor in
            try await Task.sleep(nanoseconds: 3_000_000_000)
            try await rig.start()
        }
        let run = try await check(swarm: true)
        try await starting.value
        XCTAssertEqual(run.status, 0, run.stderr)
        XCTAssertGreaterThan(run.seconds, 2.5)
        XCTAssertEqual(rig.requests.count, 1)
    }

    func testABusyAppIsUnreachableAfterTenSeconds() async throws {
        try stage()
        try rig.live()
        rig.reply = nil
        try await rig.start()
        async let tab = check(swarm: false)
        async let swarm = check(swarm: true)
        let (t, s) = try await (tab, swarm)
        XCTAssertEqual(t.status, 0)
        XCTAssertEqual(s.status, 1)
        XCTAssertEqual(s.stderr, LockText.unreachable + "\n")
        for run in [t, s] {
            XCTAssertGreaterThan(run.seconds, 9)
            XCTAssertLessThan(run.seconds, 12)
        }
    }

    /// An app from before file locks will never know the question, so "try again in a minute" would
    /// stop every commit for good.
    func testAnOlderAppNeverRefuses() async throws {
        try stage()
        try rig.live()
        try await rig.start()
        for code in ["unsupported", "unhandled", "not_implemented"] {
            rig.error = code
            let run = try await check(swarm: true)
            XCTAssertEqual(run.status, 0, code)
        }
        rig.error = "failed"
        let refused = try await check(swarm: true)
        XCTAssertEqual(refused.status, 1)
        XCTAssertEqual(refused.stderr, LockText.unreachable + "\n")
        let tab = try await check(swarm: false)
        XCTAssertEqual(tab.status, 0)
    }

    func testItsOwnTroublesNeverRefuse() async throws {
        rig.reply = held
        try await rig.start()
        try stage()
        for arguments in [["lock", "check"], ["lock", "check", "--staged", "extra"], ["lock", "check", "--bogus"], ["lock", "bogus"], ["lock"]] {
            let run = try await rig.flightdeck(arguments, cwd: rig.repo, environment: ["FLIGHT_DECK_SWARM": "1"])
            XCTAssertEqual(run.status, 2, "\(arguments)")
        }
        let nowhere = try await check(swarm: true, in: rig.root)
        XCTAssertEqual(nowhere.status, 2, "no repository")
        let noGit = try await rig.flightdeck(["lock", "check", "--staged", "--socket", rig.socket], cwd: rig.repo,
                                             environment: ["FLIGHT_DECK_SWARM": "1", "PATH": "/nowhere"])
        XCTAssertEqual(noGit.status, 2, "no git")
        try Data("junk".utf8).write(to: rig.repo.appendingPathComponent(".git/index"))
        let broken = try await check(swarm: true)
        XCTAssertEqual(broken.status, 2, "a broken index")
        XCTAssertEqual(rig.requests, [])
    }
}

/// A temp folder holding a git repository and a control socket, and the built CLI to run in it.
@MainActor
final class LockCLIRig {
    struct Run { var status: Int32; var stdout: String; var stderr: String; var seconds: Double; var tookAllInput: Bool }
    enum Input { case data(Data), closed, neverEnds(Data) }
    struct Failed: Error { let what: String }

    /// Short, because a socket's path is at most 103 bytes; real, because git names it so.
    let root: URL
    let repo: URL
    var socket: String { root.path + "/control.sock" }
    /// What the app answers; nil = nothing, ever. `error` goes first.
    var reply: WireLockReply? = WireLockReply(status: "ok")
    var error: String?
    var delay = 0.0
    private(set) var requests: [WireLockRequest] = []
    private(set) var callers: [String?] = []
    private var server: FleetSocketServer?

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fdlk-\(UUID().uuidString.prefix(8))", isDirectory: true)
        repo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
    }

    func remove() {
        stop()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: The app

    func start() async throws {
        let server = FleetSocketServer()
        server.onHello = { [unowned self] client, _ in
            callers.append(client.caller)
            return [.snapshot(seq: 1, fleet: .empty, reason: .initial)]
        }
        server.onRequest = { [unowned self] _, cid, request, reply in
            guard case .lock(let lock) = request else { return }
            requests.append(lock)
            if let error { return reply(.err(cid: cid, code: error)) }
            guard let answer = self.reply else { return }
            if delay == 0 { return reply(.lock(cid: cid, answer)) }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { reply(.lock(cid: cid, answer)) }
        }
        try await server.startLocal(path: socket)
        self.server = server
    }

    func reset() { requests = [] }

    func stop() {
        server?.stop()
        server = nil
        unlink(socket)
    }

    func leaveADeadSocket() throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &address.sun_path) { space in socket.withCString { strlcpy(space.baseAddress!, $0, space.count) } }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else { throw Failed(what: "bind: \(errno)") }
    }

    // MARK: The marker a miss leaves

    var marker: URL { root.appendingPathComponent("locks/edit-hook-slow") }
    var markerExists: Bool { FileManager.default.fileExists(atPath: marker.path) }

    func mark(secondsAgo: Double) throws {
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: marker)
        try FileManager.default.setAttributes([.modificationDate: Date() - secondsAgo], ofItemAtPath: marker.path)
    }

    // MARK: Where the app last knew of a live swarm

    var liveFile: URL { root.appendingPathComponent("locks/live-checkouts") }

    func live() throws { try live(#"{"v":1,"checkouts":["\#(repo.path)"]}"#) }
    func live(_ text: String?) throws {
        try? FileManager.default.removeItem(at: liveFile)
        guard let text else { return }
        try FileManager.default.createDirectory(at: liveFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: liveFile)
    }

    // MARK: Git

    /// None of the user's own git settings or hooks.
    var gitEnvironment: [String: String] {
        ["PATH": "/usr/bin:/bin", "HOME": root.path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    func write(_ path: String, _ text: String) throws {
        let url = repo.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func commit(_ files: [String: String]) throws {
        for (path, text) in files { try write(path, text) }
        try git("add", ".")
        try git("commit", "-qm", "setup")
    }

    func git(_ arguments: String...) throws {
        let run = try gitRun(arguments)
        guard run.status == 0 else { throw Failed(what: "git \(arguments): \(run.stderr)") }
    }

    /// Stages files by name alone, all with the same content.
    func stageMany(_ paths: [String]) throws {
        try write("one", "1")
        let blob = try output("hash-object", "-w", "one").trimmingCharacters(in: .whitespacesAndNewlines)
        let index = paths.map { "100644 \(blob)\t\($0)\n" }.joined()
        let run = try gitRun(["update-index", "--index-info"], stdin: Data(index.utf8))
        guard run.status == 0 else { throw Failed(what: run.stderr) }
    }

    func gitStatus(_ arguments: String...) throws -> Int32 { try gitRun(arguments).status }
    func output(_ arguments: String...) throws -> String { try gitRun(arguments).stdout }

    private func gitRun(_ arguments: [String], stdin: Data = Data()) throws -> Run {
        try Self.spawn("/usr/bin/git", arguments, cwd: repo, environment: gitEnvironment, stdin: .data(stdin), scratch: root)
    }

    /// git, with the commit guard as its pre-commit hook and the app running.
    func guarded(_ arguments: String..., in sub: String = "") async throws -> Run { try await guarded(arguments, in: sub) }

    private func guarded(_ arguments: [String], in sub: String) async throws -> Run {
        let hook = repo.appendingPathComponent(".git/hooks/pre-commit")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n'\(Self.cli)' lock check --staged --socket '\(socket)' </dev/null\n[ $? -ne 1 ]\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        try await start()
        defer { stop() }
        return try await spawnAsync("/usr/bin/git", arguments, cwd: repo.appendingPathComponent(sub), environment: gitEnvironment, stdin: .data(Data()))
    }

    /// What the guard asked the app during a commit that went through.
    func commitThroughTheGuard(_ arguments: String..., in sub: String = "") async throws -> WireLockRequest? {
        let run = try await guarded(arguments, in: sub)
        guard run.status == 0 else { throw Failed(what: "git \(arguments): \(run.stderr)") }
        return requests.last
    }

    // MARK: Processes

    static var cli: String {
        Bundle(for: LockCLIRig.self).bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MacOS/flightdeck").path
    }

    func flightdeck(_ arguments: [String], cwd: URL? = nil, stdin: Input = .data(Data()), environment: [String: String] = [:]) async throws -> Run {
        try await run(Self.cli, arguments, cwd: cwd, stdin: stdin, environment: environment)
    }

    func run(_ executable: String, _ arguments: [String], cwd: URL? = nil, stdin: Input = .data(Data()), environment: [String: String] = [:]) async throws -> Run {
        try await spawnAsync(executable, arguments, cwd: cwd ?? root, environment: gitEnvironment.merging(environment) { $1 }, stdin: stdin)
    }

    private func spawnAsync(_ executable: String, _ arguments: [String], cwd: URL, environment: [String: String], stdin: Input) async throws -> Run {
        let scratch = root
        return try await withCheckedThrowingContinuation { done in
            DispatchQueue.global().async {
                done.resume(with: Result { try Self.spawn(executable, arguments, cwd: cwd, environment: environment, stdin: stdin, scratch: scratch) })
            }
        }
    }

    /// Output goes to files, so a full pipe can never hold the child up.
    nonisolated private static func spawn(_ executable: String, _ arguments: [String], cwd: URL, environment: [String: String],
                                          stdin: Input, scratch: URL) throws -> Run {
        let out = scratch.appendingPathComponent("out-\(UUID().uuidString)"), err = scratch.appendingPathComponent("err-\(UUID().uuidString)")
        for file in [out, err] { _ = FileManager.default.createFile(atPath: file.path, contents: nil) }
        defer { for file in [out, err] { try? FileManager.default.removeItem(at: file) } }
        let process = Process()
        process.currentDirectoryURL = cwd
        process.environment = environment
        process.standardOutput = try FileHandle(forWritingTo: out)
        process.standardError = try FileHandle(forWritingTo: err)
        let pipe = Pipe()
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        if case .closed = stdin {
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", #"exec "$@" <&-"#, "sh", executable] + arguments
            process.standardInput = FileHandle.nullDevice
        } else {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardInput = pipe
        }
        let started = ContinuousClock.now
        try process.run()
        var tookAll = true
        switch stdin {
        case .data(let data):
            do { try pipe.fileHandleForWriting.write(contentsOf: data) } catch { tookAll = false }
            try? pipe.fileHandleForWriting.close()
        case .neverEnds(let data): try? pipe.fileHandleForWriting.write(contentsOf: data)
        case .closed: break
        }
        let tooLong = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: tooLong)
        process.waitUntilExit()
        tooLong.cancel()
        let seconds = started.duration(to: .now) / .seconds(1)
        func text(_ file: URL) -> String { (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) } ?? "" }
        return Run(status: process.terminationReason == .exit ? process.terminationStatus : 128 + process.terminationStatus,
                   stdout: text(out), stderr: text(err), seconds: seconds, tookAllInput: tookAll)
    }
}
