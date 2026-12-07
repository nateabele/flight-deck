import Darwin
import XCTest
import IntakeKit

final class RoundExecutorTests: XCTestCase {
    let codexA = ModelChoice(agent: .codex, model: "A", effort: "high")
    let claudeB = ModelChoice(agent: .claude, model: "B", effort: "medium")
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("RoundExecutorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("project"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    var store: TapeStore { TapeStore(intakeDirectory: root.appendingPathComponent("intake")) }
    var project: URL { root.appendingPathComponent("project") }
    var work: URL { store.workDirectory() }

    /// Checks the `--allowedTools`/`--disallowedTools` VALUES only, not the whole argv — the
    /// prompt itself is one of `arguments` too, and the polish-family prompt legitimately says
    /// the word "bv" in prose (pointing at the analytics files); only the tool-allow flags are
    /// the thing that must never mention it.
    func hasBvAllow(_ args: [String]) -> Bool {
        for flag in ["--allowedTools", "--disallowedTools"] {
            if let i = args.firstIndex(of: flag), args[i + 1].contains("bv") { return true }
        }
        return false
    }

    /// A minimal real `.beads` directory under `project` — `ShadowGraph.build`'s copy step is
    /// real `FileManager`, not the fake runner, so a shadow-success test needs something on
    /// disk to copy from (mirrors `ShadowGraphTests.makeProject`). Left uncalled, `project` has
    /// no `.beads` at all, which is exactly what exercises the build-failure path.
    func makeProjectBeads() throws {
        let beads = project.appendingPathComponent(".beads", isDirectory: true)
        try FileManager.default.createDirectory(at: beads, withIntermediateDirectories: true)
        try Data("placeholder\n".utf8).write(to: beads.appendingPathComponent("marker.txt"))
    }

    func config(drafters: [Slot]? = nil, integrator: ModelChoice? = nil, polisher: ModelChoice? = nil) -> RoundConfig {
        RoundConfig(drafters: drafters ?? [Slot(codexA)], synthesizer: Slot(codexA, persona: .arbiter),
                    reviewer: Slot(claudeB), integrator: integrator ?? claudeB, encoder: codexA,
                    polisher: polisher ?? claudeB, refinementCap: 2, polishCap: 1, freshEyesAndDedup: false,
                    defaultPlay: .step, customized: false)
    }

    func inputs(_ config: RoundConfig, tape: Tape = Tape()) -> RoundInputs {
        let fixed = now
        return RoundInputs(intake: Intake(projectPath: project.path, intent: "Add dark mode"), config: config, tape: tape,
                           store: store, project: project,
                           environment: ["PATH": "/usr/bin:/bin", "CLAUDECODE": "1", "CLAUDE_CODE_CHILD_SESSION": "1"],
                           now: { fixed })
    }

    /// An empty home by default, so the operator's own `~/.claude/settings.json` never leaks in.
    var home: URL { root.appendingPathComponent("home") }
    func executor(_ runner: CommandRunner, sandbox: AgentSandbox = .disabled) -> RoundExecutor {
        RoundExecutor(runner: runner, graphReader: GraphReader(runner: runner, environment: [:]), userHome: home, sandbox: sandbox)
    }

    /// Writes a checkpoint's files the way the runner would, and appends it to `tape`.
    func seed(_ tape: inout Tape, _ stage: Stage, round: Int = 0, files: [String: String]) throws {
        let id = (tape.head?.id ?? 0) + 1
        let dir = store.checkpointDirectory(id)
        for (path, text) in files {
            let url = dir.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        tape.checkpoints.append(Checkpoint(id: id, parent: tape.head?.id, stage: stage, round: round, major: true,
                                           createdAt: now))
    }

    func checkpoint(_ r: RoundResult, file: StaticString = #filePath, line: UInt = #line) throws -> (Checkpoint, [String: Data]) {
        guard case .checkpoint(let cp, let files) = r else { XCTFail("expected a checkpoint, got \(r)", file: file, line: line); throw CancellationError() }
        return (cp, files)
    }
    func paused(_ r: RoundResult, file: StaticString = #filePath, line: UInt = #line) throws -> (Diagnosis, RoundRecord) {
        guard case .paused(let d, let rec) = r else { XCTFail("expected a pause, got \(r)", file: file, line: line); throw CancellationError() }
        return (d, rec)
    }
    func text(_ d: Data?) -> String? { d.map { String(decoding: $0, as: UTF8.self) } }

    let draftPlan = "# Plan\n\n## Scope\nOne\n"
    func review(_ n: Int) -> String {
        json(ReviewOutput(changes: (0..<n).map { ProposedChange(section: "## Scope", rationale: "r\($0)", edit: "add \($0)") },
                          summary: "found \(n)"))
    }

    /// The integrator appends a section to `work/plan.md` — really editing the file, as the
    /// real one would with Edit/Write.
    func editingIntegrator(_ call: ScriptedHarnessRunner.Call) -> CommandResult {
        let plan = call.cwd.appendingPathComponent("plan.md")
        let before = (try? String(contentsOf: plan, encoding: .utf8)) ?? ""
        try! (before + "\n## Added\nnew line\n").write(to: plan, atomically: true, encoding: .utf8)
        return ok(call, "int-1", json(IntegrateOutput(agree: 1, somewhat: 1, disagree: 0, notes: "applied")))
    }

    // MARK: - Draft

    func testDraftRoundWritesEachDraft() async throws {
        let runner = ScriptedHarnessRunner { call in ok(call, "s-\(call.model!)", json(DraftOutput(plan: "# From \(call.model!)"))) }
        let cfg = config(drafters: [Slot(codexA, persona: .arbiter), Slot(claudeB, persona: .realist)])
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true), inputs(cfg)))

        XCTAssertEqual(cp.id, 1); XCTAssertNil(cp.parent); XCTAssertEqual(cp.stage, .draft)
        XCTAssertEqual(text(files["drafts/0.md"]), "# From A")
        XCTAssertEqual(text(files["drafts/1.md"]), "# From B")
        XCTAssertEqual(cp.record.slots.map(\.status), [.ok, .ok])
        XCTAssertEqual(cp.record.slots.map(\.sessionID), ["s-A", "s-B"])
        XCTAssertEqual(cp.record.slots.map(\.persona), [.arbiter, .realist])
        let drafters = runner.calls("drafter")
        XCTAssertEqual(drafters.count, 2)
        for c in drafters {
            XCTAssertTrue(c.processGroup)
            XCTAssertEqual(c.cwd.standardizedFileURL, project.standardizedFileURL)
        }
        let claude = try XCTUnwrap(drafters.first { $0.executable == "claude" })
        XCTAssertTrue(claude.arguments.contains("--effort") && claude.arguments.contains("medium"))
        XCTAssertNil(claude.environment["CLAUDE_CODE_CHILD_SESSION"], "else claude skips saving its transcript")
        XCTAssertNil(claude.environment["CLAUDECODE"])
        XCTAssertEqual(claude.environment["PATH"], "/usr/bin:/bin")
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appendingPathComponent("graph.json").path))
    }

    /// A seat's CLI never acts as anyone on Flight Deck's control socket: the runner's own token
    /// (in the runner's environment) stays the runner's, and an absent token would read as the
    /// unscoped human, so every seat carries the value the socket refuses as invalid, the one a
    /// thread's agent carries.
    func testEverySeatCarriesAFailClosedControlCallerNeverTheRunnerToken() async throws {
        let runnerToken = "intake-runner:\(UUID().uuidString).abc123"
        let runner = ScriptedHarnessRunner { call in ok(call, "s-\(call.model!)", json(DraftOutput(plan: "# From \(call.model!)"))) }
        var i = inputs(config(drafters: [Slot(codexA), Slot(claudeB)]))
        i.environment["FLIGHT_DECK_CALLER"] = runnerToken
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true), i))
        let seats = runner.calls("drafter")
        XCTAssertEqual(seats.count, 2)
        for seat in seats {
            XCTAssertEqual(seat.environment["FLIGHT_DECK_CALLER"], ThreadTurnExecutor.agentCaller, seat.executable)
            XCTAssertFalse(seat.environment.values.contains(runnerToken))
        }
    }

    /// Re-review C-2: a gemini seat is refused under the default sandbox, with the reason and
    /// the fix, and neither the sign-in check nor the run is spawned.
    func testAGeminiSeatIsRefusedWithTheFix() async throws {
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: bin.appendingPathComponent("agy"))
        chmod(bin.appendingPathComponent("agy").path, 0o755)
        let runner = ScriptedHarnessRunner { call in ok(call, "s", json(DraftOutput(plan: "# P"))) }
        var i = inputs(config(drafters: [Slot(ModelChoice(agent: .gemini, model: "gemini-3.8-pro", effort: "high"))]))
        i.environment["PATH"] = bin.path
        let sandbox = AgentSandbox(userHome: home, tempRoot: root.appendingPathComponent("tmp"))
        let result = try await executor(runner, sandbox: sandbox).run(PlannedRound(stage: .draft, round: 0, major: true), i)
        XCTAssertTrue("\(result)".contains("reads its own login"), "\(result)")
        XCTAssertTrue("\(result)".contains("Pick another agent for this slot."), "\(result)")
        XCTAssertTrue(runner.calls.filter { $0.executable != "br" && $0.executable != "bv" }.isEmpty, "\(runner.calls.map(\.arguments))")
    }

    /// Re-review N-5: a seat whose account logs in with an API key fails to authenticate inside
    /// the sandbox (the key is withheld), and its pause names the key and the CLI's own login.
    func testASeatThatFailsToSignInNamesTheWithheldKey() async throws {
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: bin.appendingPathComponent("claude"))
        chmod(bin.appendingPathComponent("claude").path, 0o755)
        let runner = ScriptedHarnessRunner { _ in CommandResult(stdout: Data(), stderr: "Invalid API key · Please run /login", exitCode: 1) }
        var i = inputs(config(drafters: [Slot(claudeB)]))
        i.environment["PATH"] = bin.path
        i.environment["ANTHROPIC_API_KEY"] = "sk-value"
        let sandbox = AgentSandbox(userHome: home, tempRoot: root.appendingPathComponent("tmp"))
        let result = try await executor(runner, sandbox: sandbox).run(PlannedRound(stage: .draft, round: 0, major: true), i)
        XCTAssertTrue("\(result)".contains("ANTHROPIC_API_KEY"), "\(result)")
        XCTAssertTrue("\(result)".contains("own login"), "\(result)")
        XCTAssertFalse("\(result)".contains("sk-value"), "never the value")
    }

    /// Review C-5: the sign-in check a gemini seat runs first (`agy models`) is a launch of the
    /// agent's CLI in the repo too, so it runs inside the sandbox, with nothing writable.
    func testTheSignInPreflightRunsInsideTheSandboxToo() async throws {
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: bin.appendingPathComponent("agy"))
        chmod(bin.appendingPathComponent("agy").path, 0o755)
        let runner = ScriptedHarnessRunner { call in ok(call, "s", json(DraftOutput(plan: "# P"))) }
        var i = inputs(config(drafters: [Slot(ModelChoice(agent: .gemini, model: "gemini-3.8-pro", effort: "high"))]))
        i.environment["PATH"] = bin.path
        // agy is refused by default (re-review C-2); this checks the wrap the preflight gets once it is not.
        let sandbox = AgentSandbox(userHome: home, tempRoot: root.appendingPathComponent("tmp"), refusedAgents: [])
        _ = try await executor(runner, sandbox: sandbox).run(PlannedRound(stage: .draft, round: 0, major: true), i)
        let check = try XCTUnwrap(runner.calls.first { $0.arguments.last == "models" }, "\(runner.calls.map(\.arguments))")
        XCTAssertEqual(check.executable, "/usr/bin/sandbox-exec")
        XCTAssertTrue(check.arguments.contains(bin.appendingPathComponent("agy").path), "\(check.arguments)")
        XCTAssertFalse(check.arguments.contains { $0.hasPrefix("WRITE_") }, "the check writes nothing")
    }

    /// Stream C: every seat runs inside the agent sandbox, with the repo and its readable folders
    /// open, and the integrator's work dir writable.
    func testEverySeatRunsInsideTheAgentSandbox() async throws {
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["codex", "claude"] {
            try Data("#!/bin/sh\n".utf8).write(to: bin.appendingPathComponent(name))
            chmod(bin.appendingPathComponent(name).path, 0o755)
        }
        // The scripted runner sees the wrapped command; it answers by the CLI the wrapper runs.
        let runner = ScriptedHarnessRunner { call in ok(call, "s", json(DraftOutput(plan: "# P"))) }
        var i = inputs(config(drafters: [Slot(codexA), Slot(claudeB)]))
        i.environment["PATH"] = bin.path
        let sandbox = AgentSandbox(userHome: home, tempRoot: root.appendingPathComponent("tmp"))
        _ = try await executor(runner, sandbox: sandbox).run(PlannedRound(stage: .draft, round: 0, major: true), i)
        let seats = runner.calls.filter { $0.executable != "br" && $0.executable != "bv" }
        XCTAssertEqual(seats.count, 2)
        for call in seats {
            XCTAssertEqual(call.executable, "/usr/bin/sandbox-exec")
            XCTAssertTrue(call.arguments.contains { $0.hasPrefix(bin.path + "/") }, "\(call.arguments)")
            XCTAssertTrue(call.arguments.contains { $0.hasPrefix("READ_") && $0.hasSuffix(self.project.lastPathComponent) },
                          "the repo is readable")
        }
    }

    /// No `sandbox-exec`: the seat is refused with the reason and the round pauses; nothing runs.
    func testASeatWithoutSandboxExecPausesTheRound() async throws {
        let runner = ScriptedHarnessRunner { call in ok(call, "s", json(DraftOutput(plan: "# P"))) }
        let result = try await executor(runner, sandbox: AgentSandbox(sandboxExecPath: "/nonexistent/sandbox-exec"))
            .run(PlannedRound(stage: .draft, round: 0, major: true), inputs(config()))
        XCTAssertTrue("\(result)".contains("never runs unconfined"), "\(result)")
        XCTAssertTrue(runner.calls.filter { $0.executable != "br" && $0.executable != "bv" }.isEmpty)
    }

    /// `--restricted` drops the user settings' `env`; the executor puts it back for
    /// claude children only, under the explicit environment, and before the unsets.
    func testClaudeChildrenGetTheUserSettingsEnvUnderneathTheProcessEnv() async throws {
        let settings = home.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"env":{"ANTHROPIC_BASE_URL":"http://localhost:8787","PATH":"/settings/bin","CLAUDECODE":"1"}}"#.utf8)
            .write(to: settings)
        let runner = ScriptedHarnessRunner { call in ok(call, "s", json(DraftOutput(plan: "# P"))) }
        let cfg = config(drafters: [Slot(codexA), Slot(claudeB)])
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true), inputs(cfg)))
        let claude = try XCTUnwrap(runner.calls("drafter").first { $0.executable == "claude" })
        XCTAssertEqual(claude.environment["ANTHROPIC_BASE_URL"], "http://localhost:8787")
        XCTAssertEqual(claude.environment["PATH"], "/usr/bin:/bin", "the explicit environment wins")
        XCTAssertNil(claude.environment["CLAUDECODE"], "the unsets run after the merge")
        let codex = try XCTUnwrap(runner.calls("drafter").first { $0.executable == "codex" })
        XCTAssertNil(codex.environment["ANTHROPIC_BASE_URL"])
    }

    /// Every seat runs as the account the app resolved for its AGENT when the runner started
    /// (`RunnerAccounts`, unify brief R9): claude via `CLAUDE_CONFIG_DIR` and that home's own
    /// settings `env`, codex via `CODEX_HOME`. Both seats of one agent bill the same account, and
    /// each seat's activity records the account id usage attribution credits.
    func testEverySeatRunsAsItsAgentsResolvedAccount() async throws {
        let workHome = root.appendingPathComponent("accounts/work")
        try FileManager.default.createDirectory(at: workHome, withIntermediateDirectories: true)
        try Data(#"{"env":{"ANTHROPIC_BASE_URL":"http://work"}}"#.utf8).write(to: workHome.appendingPathComponent("settings.json"))
        let codexHome = root.appendingPathComponent("accounts/cx")
        let claudeID = UUID(), codexID = UUID()
        let accounts = RunnerAccounts(agents: [
            .claude: RunnerAccounts.Entry(accountID: claudeID, home: workHome, label: "Work pool · Work"),
            .codex: RunnerAccounts.Entry(accountID: codexID, home: codexHome, label: "CX"),
        ])
        var codexC = codexA; codexC.model = "C"
        let runner = ScriptedHarnessRunner { call in ok(call, "s-\(call.model!)", json(DraftOutput(plan: "# P"))) }
        let cfg = config(drafters: [Slot(claudeB), Slot(codexC), Slot(codexA)])
        var inputs = inputs(cfg)
        inputs.accounts = accounts
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true), inputs))
        let drafters = runner.calls("drafter")
        let claude = try XCTUnwrap(drafters.first { $0.executable == "claude" })
        XCTAssertEqual(claude.environment["CLAUDE_CONFIG_DIR"], workHome.path)
        XCTAssertEqual(claude.environment["ANTHROPIC_BASE_URL"], "http://work")
        XCTAssertNil(claude.environment["CLAUDE_CODE_CHILD_SESSION"])
        for model in ["A", "C"] {
            let codex = try XCTUnwrap(drafters.first { $0.model == model })
            XCTAssertEqual(codex.environment["CODEX_HOME"], codexHome.path, "every codex seat bills the project's codex account")
        }
        let activities = store.runNames(forRound: PlannedRound(stage: .draft, round: 0, major: true)).compactMap { name -> SeatActivity? in
            let file = store.runDirectory(name).appendingPathComponent("activity.json")
            return try? IntakeJSON.decoder.decode(SeatActivity.self, from: Data(contentsOf: file))
        }
        XCTAssertEqual(Set(activities.filter { $0.agent == .claude }.map(\.accountID)), [claudeID])
        XCTAssertEqual(Set(activities.filter { $0.agent == .codex }.map(\.accountID)), [codexID])
    }

    /// A built-in account is credited by id but its CLI keeps its own default home: no home
    /// variable is set, exactly as before planning billed projects.
    func testABuiltInAccountSetsNoHomeVariable() async throws {
        let builtIn = UUID()
        let runner = ScriptedHarnessRunner { call in ok(call, "s", json(DraftOutput(plan: "# P"))) }
        var inputs = inputs(config(drafters: [Slot(claudeB)]))
        inputs.accounts = RunnerAccounts(agents: [.claude: RunnerAccounts.Entry(accountID: builtIn, home: nil, label: "Default"),
                                                  .codex: RunnerAccounts.Entry(accountID: nil, home: nil, label: "Codex built-in")])
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true), inputs))
        let claude = try XCTUnwrap(runner.calls("drafter").first)
        XCTAssertNil(claude.environment["CLAUDE_CONFIG_DIR"])
    }

    /// No `accounts.json` (a runner a pre-R9 build spawned): every seat on its built-in home.
    func testNoResolvedAccountsRunsEverySeatOnItsBuiltInHome() async throws {
        let runner = ScriptedHarnessRunner { call in ok(call, "s-\(call.model!)", json(DraftOutput(plan: "# P"))) }
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true),
                                                          inputs(config(drafters: [Slot(claudeB), Slot(codexA)]))))
        for call in runner.calls("drafter") {
            XCTAssertNil(call.environment["CLAUDE_CONFIG_DIR"])
            XCTAssertNil(call.environment["CODEX_HOME"])
        }
    }

    /// An agent the runner's accounts leave out pauses its seat rather than billing a login the
    /// project never chose.
    func testAnAgentWithNoResolvedAccountPausesRatherThanRunOnTheBuiltInHome() async throws {
        let runner = ScriptedHarnessRunner { call in ok(call, "s", json(DraftOutput(plan: "# P"))) }
        var inputs = inputs(config(drafters: [Slot(claudeB)]))
        inputs.accounts = RunnerAccounts(agents: [.codex: RunnerAccounts.Entry(accountID: nil, home: nil, label: "Codex built-in")])
        let result = try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true), inputs)
        guard case .paused(let diagnosis, _) = result else { return XCTFail("expected a pause, got \(result)") }
        XCTAssertTrue(diagnosis.detail.contains("No account was resolved for Claude"), diagnosis.detail)
        XCTAssertTrue(runner.calls("drafter").isEmpty, "nothing ran")
    }

    /// A seat that fails before its CLI spawns still leaves a finished `activity.json` saying
    /// why: intake 2F3E8975's refused gemini primary left only `schema.json`, seen nowhere.
    func testASeatThatFailsBeforeSpawningRecordsWhyInItsActivity() async throws {
        let runner = ScriptedHarnessRunner { call in ok(call, "s", json(DraftOutput(plan: "# P"))) }
        var inputs = inputs(config(drafters: [Slot(claudeB)]))
        inputs.accounts = RunnerAccounts(agents: [.codex: RunnerAccounts.Entry(accountID: nil, home: nil, label: "Codex built-in")])
        _ = try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true), inputs)
        let data = try Data(contentsOf: store.runDirectory("draft-0-drafter-0").appendingPathComponent("activity.json"))
        let activity = try IntakeJSON.decoder.decode(SeatActivity.self, from: data)
        XCTAssertTrue(activity.finished)
        XCTAssertEqual(activity.agent, .claude)
        XCTAssertTrue(activity.error?.contains("No account was resolved for Claude") == true, activity.error ?? "nil")
    }

    /// Intake 2F3E8975's codex drafter, word for word: the row says what stderr said, and the
    /// diagnosis drops the stdin notice and the container's watchdog teardown.
    func testAFailedSeatSaysWhatItsStderrSaid() async throws {
        let stderr = """
            Reading additional input from stdin...
            Failed to read output schema file /i/runs/draft-0-drafter-0/schema.json: No such file or directory (os error 2)
            /opt/fd/bin/fd-agent-init: line 15:    16 Killed                  /opt/fd/bin/fd-watchdog

            """
        let runner = ScriptedHarnessRunner { _ in failed(stderr) }
        let (d, _) = try paused(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true),
                                                               inputs(config(drafters: [Slot(codexA)]))))
        let reason = "Failed to read output schema file /i/runs/draft-0-drafter-0/schema.json: No such file or directory (os error 2)"
        XCTAssertEqual(d.detail, reason)
        let data = try Data(contentsOf: store.runDirectory("draft-0-drafter-0").appendingPathComponent("activity.json"))
        XCTAssertEqual(try IntakeJSON.decoder.decode(SeatActivity.self, from: data).error, "exited 1: " + reason)
    }

    /// A seat on Auto runs its agent's top model from the list for the account it bills, and the
    /// record names that model; a seat on a retired model runs Auto's pick, and the note says so.
    func testAutoSeatsRunTheTopModelAndRetiredModelsAreReplaced() async throws {
        let runner = ScriptedHarnessRunner { call in ok(call, "s-\(call.model!)", json(DraftOutput(plan: "# From \(call.model!)"))) }
        let lists: @Sendable (AgentID, String?) -> [ModelOption] = { agent, _ in
            agent == .codex ? [ModelOption(id: "gpt-top", name: "Top"), ModelOption(id: "gpt-next", name: "Next")] : []
        }
        let auto = ModelChoice(agent: .codex, model: "auto", effort: "high")
        let retired = ModelChoice(agent: .codex, model: "gpt-gone", effort: "high")
        let cfg = config(drafters: [Slot(auto, persona: .arbiter), Slot(retired, persona: .realist)])
        let executor = RoundExecutor(runner: runner, graphReader: GraphReader(runner: runner, environment: [:]), userHome: home,
                                     sandbox: .disabled, modelLists: lists)
        let (cp, _) = try checkpoint(try await executor.run(PlannedRound(stage: .draft, round: 0, major: true), inputs(cfg)))
        XCTAssertEqual(runner.calls("drafter").map(\.model), ["gpt-top", "gpt-top"])
        XCTAssertEqual(cp.record.slots.map(\.used.model), ["gpt-top", "gpt-top"])
        XCTAssertEqual(cp.record.note?.split(separator: "\n").first, "Codex no longer offers gpt-gone, so Auto ran gpt-top in its place.",
                       "the fixture's other seats name a model \"A\" the list lacks, and get their own line")
    }

    func testDrafterFallsBackOnce() async throws {
        let runner = ScriptedHarnessRunner { call in
            call.model == "A" ? failed("Error: 401 Unauthorized") : ok(call, "fb", json(DraftOutput(plan: "# Fallback")))
        }
        let cfg = config(drafters: [Slot(codexA, fallback: claudeB)])
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true), inputs(cfg)))
        XCTAssertEqual(text(files["drafts/0.md"]), "# Fallback")
        let slot = try XCTUnwrap(cp.record.slots.first)
        XCTAssertEqual(slot.status, .substituted)
        XCTAssertEqual(slot.requested, codexA)
        XCTAssertEqual(slot.used, claudeB)
        XCTAssertEqual(slot.diagnosis?.category, .authExpired, "the record keeps why the primary was replaced")
        XCTAssertEqual(slot.sessionID, "fb")
        XCTAssertEqual(runner.calls("drafter").map(\.model), ["A", "B"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.runDirectory("draft-0-drafter-0-fallback").appendingPathComponent("run.json").path))
    }

    func testAllDraftersFailPausesTape() async throws {
        // Drafter 0 (and its fallback) fail on auth, drafter 1 (and its fallback) on a rate
        // limit: the pause carries drafter 0's diagnosis, not whichever finished last.
        let runner = ScriptedHarnessRunner { call in
            call.prompt.contains("Your lens: global coherence") ? failed("Error: 401 Unauthorized")
                                                                 : failed("Error: 429 rate limit exceeded")
        }
        let cfg = config(drafters: [Slot(codexA, persona: .arbiter, fallback: claudeB),
                                    Slot(claudeB, persona: .realist, fallback: codexA)])
        let (d, rec) = try paused(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true), inputs(cfg)))
        XCTAssertEqual(d.category, .authExpired)
        XCTAssertEqual(rec.slots.map(\.status), [.failed, .failed])
        XCTAssertEqual(rec.slots.map { $0.diagnosis?.category }, [.authExpired, .rateLimited])
        XCTAssertEqual(runner.calls("drafter").count, 4, "each drafter plus its fallback, exactly once")
    }

    /// A drafter's own words are not a diagnosis: this one wrote about "401 authentication"
    /// and then died, which is a crash to retry — not a login to renew.
    func testDrafterExitingNonzeroIsNotDiagnosedFromItsOwnText() async throws {
        let runner = ScriptedHarnessRunner { call in
            let out = codexOK("d", json(DraftOutput(plan: "Handle 401 authentication failures"))).stdout
            return CommandResult(stdout: out, stderr: "", exitCode: 1)
        }
        let (d, rec) = try paused(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true),
                                                                 inputs(config())))
        XCTAssertEqual(d.category, .harnessError)
        XCTAssertEqual(rec.slots.first?.diagnosis?.category, .harnessError)
    }

    /// Annotations are consumed by whichever round runs next — here a polish round, long after
    /// refinement ended — and reach its prompt in the shared steering words.
    func testPolishConsumesAnnotations() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch(add: [self.newBead])))
        }
        var tape = try polishTape()
        tape.pendingNotes = [PlanNote(note: "split the auth bead")]
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                    inputs(config(), tape: tape)))
        XCTAssertEqual(cp.record.annotations.map(\.note), ["split the auth bead"])
        let polisher = try XCTUnwrap(runner.calls("polisher").first)
        XCTAssertTrue(polisher.prompt.contains("The human steering this plan says:\n- split the auth bead"), polisher.prompt)
    }

    func testContextReadsCalibrationJSON() async throws {
        let calibration = EstimateCalibration(sampleCount: 6, ratio: 2.0)
        try FileManager.default.createDirectory(at: store.intakeDirectory, withIntermediateDirectories: true)
        try IntakeJSON.encoder.encode(calibration).write(to: store.intakeDirectory.appendingPathComponent("calibration.json"))
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch(add: [self.newBead])))
        }
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                          inputs(config(), tape: try polishTape())))
        XCTAssertTrue(try XCTUnwrap(runner.calls("polisher").first).prompt.contains(calibration.promptBlock))
    }

    func testACorruptCalibrationJSONMeansNoCalibration() async throws {
        try FileManager.default.createDirectory(at: store.intakeDirectory, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: store.intakeDirectory.appendingPathComponent("calibration.json"))
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch(add: [self.newBead])))
        }
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                          inputs(config(), tape: try polishTape())))
        XCTAssertFalse(try XCTUnwrap(runner.calls("polisher").first).prompt.contains("Estimate calibration"))
    }

    func testDraftConsumesAnnotations() async throws {
        let runner = ScriptedHarnessRunner { call in ok(call, "d", json(DraftOutput(plan: "# P"))) }
        var tape = Tape()
        tape.pendingNotes = [PlanNote(note: "web only")]
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true),
                                                                    inputs(config(), tape: tape)))
        XCTAssertEqual(cp.record.annotations.map(\.note), ["web only"])
        XCTAssertTrue(try XCTUnwrap(runner.calls("drafter").first).prompt.contains("- web only"))
    }

    // MARK: - Synthesis / refine

    func synthesisTape() throws -> Tape {
        var tape = Tape()
        try seed(&tape, .draft, files: ["drafts/0.md": draftPlan, "drafts/1.md": "# Other"])
        return tape
    }

    func testSynthesisAppliesViaIntegratorAndCountsDelta() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            switch call.role {
            case "synthesizer": return ok(call, "syn-1", self.review(2))
            default: return self.editingIntegrator(call)
            }
        }
        let r = try await executor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                               inputs(config(), tape: try synthesisTape()))
        let (cp, files) = try checkpoint(r)
        XCTAssertEqual(cp.id, 2); XCTAssertEqual(cp.parent, 1)
        XCTAssertEqual(text(files["plan.md"]), draftPlan + "\n## Added\nnew line\n")
        XCTAssertEqual(cp.record.linesAdded, 3)
        XCTAssertEqual(cp.record.linesRemoved, 0)
        XCTAssertFalse(cp.record.sectionsChanged.isEmpty)
        XCTAssertEqual(cp.record.changeCount, 2)
        XCTAssertEqual(cp.record.tally, VerdictTally(agree: 1, somewhat: 1, disagree: 0))
        XCTAssertEqual(cp.record.slots.map(\.role), ["synthesizer", "integrator"])
        XCTAssertEqual(cp.record.slots.map(\.sessionID), ["syn-1", "int-1"])

        let synth = try XCTUnwrap(runner.calls("synthesizer").first)
        XCTAssertEqual(synth.cwd.standardizedFileURL, project.standardizedFileURL)
        XCTAssertTrue(synth.prompt.contains(store.checkpointDirectory(1).appendingPathComponent("drafts/0.md").path))
        let integrator = try XCTUnwrap(runner.calls("integrator").first)
        XCTAssertEqual(integrator.cwd.standardizedFileURL, work.standardizedFileURL, "never the project")
        XCTAssertTrue(integrator.arguments.contains("acceptEdits"))
        let changes = try JSONDecoder().decode([ProposedChange].self, from: Data(contentsOf: work.appendingPathComponent("changes.json")))
        XCTAssertEqual(changes.count, 2)
    }

    /// `work/changes.json` is overwritten by the next round, so the checkpoint keeps its own
    /// copy — the proposals are what "is this round repeating the last one" is judged on — and
    /// the integrator's per-change verdicts beside it.
    func testReviewRoundKeepsItsProposedChangesAndVerdictsInTheCheckpoint() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            guard call.role == "synthesizer" else {
                _ = self.editingIntegrator(call)
                // The counts say otherwise; the list is what the totals come from.
                return ok(call, "int", json(IntegrateOutput(agree: 0, somewhat: 0, disagree: 2, notes: "applied",
                                                            verdicts: [ChangeVerdict(index: 1, verdict: .somewhat),
                                                                       ChangeVerdict(index: 0, verdict: .agree)])))
            }
            return ok(call, "syn", self.review(2))
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                        inputs(config(), tape: try synthesisTape())))
        let changes = try IntakeJSON.decoder.decode([ProposedChange].self, from: try XCTUnwrap(files["changes.json"]))
        XCTAssertEqual(changes.map(\.rationale), ["r0", "r1"])
        let verdicts = try IntakeJSON.decoder.decode([ChangeVerdict].self, from: try XCTUnwrap(files["verdicts.json"]))
        XCTAssertEqual(verdicts, [ChangeVerdict(index: 0, verdict: .agree), ChangeVerdict(index: 1, verdict: .somewhat)])
        XCTAssertEqual(cp.record.tally, VerdictTally(agree: 1, somewhat: 1, disagree: 0))
        XCTAssertFalse(cp.record.note?.contains("tallied") ?? false, cp.record.note ?? "nil")
    }

    /// An integrator that answers in the old shape (no verdicts) still lands its round: the
    /// proposals are kept, the counts are the tally, and there is no verdicts file to mislead.
    func testIntegratorWithoutVerdictsKeepsChangesButNoVerdictsFile() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "synthesizer" ? ok(call, "syn", self.review(2)) : self.editingIntegrator(call)
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                        inputs(config(), tape: try synthesisTape())))
        XCTAssertNotNil(files["changes.json"])
        XCTAssertNil(files["verdicts.json"])
        XCTAssertEqual(cp.record.tally, VerdictTally(agree: 1, somewhat: 1, disagree: 0))
    }

    /// A reviewer that found nothing is the convergence signal; its empty list is kept too, so
    /// "this round proposed nothing" is on disk rather than inferred from a missing file.
    func testReviewWithNoChangesKeepsAnEmptyChangesFile() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "synthesizer" ? ok(call, "syn", self.review(0)) : failed("the integrator must not run")
        }
        let (_, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                       inputs(config(), tape: try synthesisTape())))
        XCTAssertEqual(try IntakeJSON.decoder.decode([ProposedChange].self, from: try XCTUnwrap(files["changes.json"])), [])
        XCTAssertNil(files["verdicts.json"])
    }

    func testIntegratorThatDidNotEditPausesWithDiagnosis() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "synthesizer" ? ok(call, "syn", self.review(2))
                : ok(call, "int", json(IntegrateOutput(agree: 2, somewhat: 0, disagree: 0, notes: "done")))
        }
        let (d, rec) = try paused(try await executor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                 inputs(config(), tape: try synthesisTape())))
        XCTAssertEqual(d.category, .invalidOutput)
        XCTAssertEqual(d.detail, "integrator reported changes but did not edit the plan")
        XCTAssertEqual(rec.slots.map(\.role), ["synthesizer", "integrator"])
        XCTAssertEqual(rec.slots.last?.status, .failed)
    }

    func testIntegratorThatDisagreedWithEverythingNeedNotEdit() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "synthesizer" ? ok(call, "syn", self.review(1))
                : ok(call, "int", json(IntegrateOutput(agree: 0, somewhat: 0, disagree: 1, notes: "no")))
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                        inputs(config(), tape: try synthesisTape())))
        XCTAssertEqual(text(files["plan.md"]), draftPlan)
        XCTAssertEqual(cp.record.linesAdded, 0)
    }

    func testReviewWithNoChangesSkipsTheIntegrator() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "synthesizer" ? ok(call, "syn", self.review(0)) : failed("the integrator must not run")
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                        inputs(config(), tape: try synthesisTape())))
        XCTAssertTrue(runner.calls("integrator").isEmpty)
        XCTAssertEqual(cp.record.changeCount, 0)
        XCTAssertEqual(cp.record.slots.map(\.role), ["synthesizer"])
        XCTAssertEqual(text(files["plan.md"]), draftPlan)
    }

    func testTallyThatDoesNotAddUpIsNotedNotPaused() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            guard call.role == "synthesizer" else {
                // Three proposed, but only two verdicts reported.
                _ = self.editingIntegrator(call)
                return ok(call, "int", json(IntegrateOutput(agree: 1, somewhat: 1, disagree: 0, notes: "applied")))
            }
            return ok(call, "syn", self.review(3))
        }
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                    inputs(config(), tape: try synthesisTape())))
        XCTAssertEqual(cp.record.changeCount, 3)
        XCTAssertTrue(cp.record.note?.contains("tallied 2 verdicts for 3 proposed changes") ?? false, cp.record.note ?? "nil")
    }

    func refineTape() throws -> Tape {
        var tape = try synthesisTape()
        try seed(&tape, .synthesis, files: ["plan.md": draftPlan])
        return tape
    }

    func testReviewerProseIsInvalidOutput() async throws {
        let runner = ScriptedHarnessRunner { call in
            call.role == "reviewer" ? codexOK("rev", "Sure! Here are my thoughts on the plan.") : failed("unreachable")
        }
        let cfg = { var c = self.config(); c.reviewer = Slot(self.codexA); return c }()
        let (d, rec) = try paused(try await executor(runner).run(PlannedRound(stage: .refine, round: 1, major: false),
                                                                 inputs(cfg, tape: try refineTape())))
        XCTAssertEqual(d.category, .invalidOutput)
        XCTAssertEqual(rec.slots.map(\.role), ["reviewer"])
        XCTAssertTrue(runner.calls("integrator").isEmpty)
    }

    func testRefineUsesFreshSessionEachRound() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "reviewer" ? ok(call, "same-session", self.review(1)) : self.editingIntegrator(call)
        }
        var tape = try refineTape()
        let ex = executor(runner)
        for round in 1...2 {
            let (cp, files) = try checkpoint(try await ex.run(PlannedRound(stage: .refine, round: round, major: round == 2),
                                                             inputs(config(), tape: tape)))
            try seed(&tape, .refine, round: round, files: ["plan.md": text(files["plan.md"])!])
            XCTAssertEqual(cp.record.slots.first?.role, "reviewer")
        }
        let reviewers = runner.calls("reviewer")
        XCTAssertEqual(reviewers.count, 2)
        XCTAssertFalse(runner.calls.contains { $0.isResume }, "no reviewer or integrator may resume")
        // Round 2 reviews round 1's output, not the synthesis plan.
        XCTAssertTrue(reviewers[1].prompt.contains(store.checkpointDirectory(3).appendingPathComponent("plan.md").path))
    }

    /// The engine starts the rotated agent: refine round k runs reviewers/integrators[(k-1) % n], and
    /// it is the one `RoundParticipants` lists for that round.
    func testRefineRunsTheRotatedReviewerAndIntegrator() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "reviewer" ? ok(call, "rev", self.review(1)) : self.editingIntegrator(call)
        }
        var cfg = config()
        cfg.reviewers = [Slot(codexA), Slot(claudeB)]
        cfg.integrators = [claudeB, codexA]
        cfg.reviewer = Slot(codexA); cfg.integrator = claudeB
        var tape = try refineTape()
        let ex = executor(runner)
        for round in TapePlanner.plannedRounds(config: cfg, tape: tape).filter({ $0.stage == .refine }) {
            let (cp, files) = try checkpoint(try await ex.run(round, inputs(cfg, tape: tape)))
            try seed(&tape, .refine, round: round.round, files: ["plan.md": text(files["plan.md"])!])
            let expected = RoundParticipants.of(round, config: cfg)
            XCTAssertEqual(cp.record.slots.map(\.role), ["reviewer", "integrator"])
            XCTAssertEqual(cp.record.slots.map(\.used), expected.map { $0.slot!.choice }, "refine \(round.round)")
        }
        XCTAssertEqual(runner.calls("reviewer").map(\.executable), ["codex", "claude"])
        XCTAssertEqual(runner.calls("integrator").map(\.executable), ["claude", "codex"])
    }

    /// Polish rounds, fresh eyes and dedup walk the polishers rotation: 1...M, then M, M+1.
    func testPolishStageRunsTheRotatedPolisher() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch(add: [self.newBead])))
        }
        var cfg = config()
        cfg.polishers = [claudeB, codexA]
        cfg.polisher = claudeB
        cfg.freshEyesAndDedup = true
        let tape = try polishTape()
        let rounds = TapePlanner.plannedRounds(config: cfg, tape: tape).filter { [.polish, .freshEyes, .dedup].contains($0.stage) }
        XCTAssertEqual(rounds.map(\.stage), [.polish, .freshEyes, .dedup])
        for round in rounds {
            let (cp, _) = try checkpoint(try await executor(runner).run(round, inputs(cfg, tape: tape)))
            XCTAssertEqual(cp.record.slots.map(\.used), RoundParticipants.of(round, config: cfg).map { $0.slot!.choice })
        }
        XCTAssertEqual(runner.calls("polisher").map(\.executable), ["claude", "codex", "claude"])
    }

    /// A plan encoded before the 1-240 estimate range (a 900-minute task): a polish patch that
    /// leaves that task alone is taken as it is, with no correction turn. Held to the range, the
    /// untouched task sent Polish 5 of a 63-task plan into a correction that rewrote 56 tasks and
    /// ran past Gemini's 64K-token reply (2026-11-27). A task the patch writes is still checked.
    func testAPolishPatchIsNotHeldToTheEstimateRangeOnTasksItLeavesAlone() async throws {
        var tape = try refineTape()
        let legacy = ChangeOp.createBead(NewBead(tempId: "old", title: "Old", description: "d", estimateMinutes: 900))
        let cs = ChangeSet(graphObservedAt: encodeObservedAt, ops: [legacy,
            .editBead(id: "fd-1", set: FieldSet(title: "Renamed"), pre: existingPre, delivery: nil)])
        let graph = GraphSnapshot(beads: ["fd-1": BeadSnapshot(id: "fd-1", title: "Existing", status: "open")])
        try seed(&tape, .encode, files: ["changeset.json": String(decoding: try cs.encoded(), as: UTF8.self), "plan.md": draftPlan,
                                         "graph.json": json(graph)])
        let runner = ScriptedHarnessRunner { [unowned self] call in ok(call, "pol", self.patchReply(ChangeSetPatch(add: [self.newBead]))) }
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                        inputs(config(), tape: tape)))
        XCTAssertEqual(runner.calls("correction").count, 0, "no correction for a task the patch never touched")
        XCTAssertEqual(cp.record.slots.last?.status, .ok)
        let out = try ChangeSet.decode(try XCTUnwrap(files["changeset.json"]))
        XCTAssertEqual(out.ops.first, legacy, "the old estimate is kept as it was")

        let rewrite = ChangeSetPatch(replace: [.init(index: 0, op: .createBead(NewBead(tempId: "old", title: "Older", description: "d",
                                                                                         estimateMinutes: 900)))])
        let strict = ScriptedHarnessRunner { [unowned self] call in ok(call, "pol", self.patchReply(rewrite)) }
        _ = try paused(try await executor(strict).run(PlannedRound(stage: .polish, round: 1, major: true), inputs(config(), tape: tape)))
        let correction = try XCTUnwrap(strict.calls("correction").first)
        XCTAssertTrue(correction.prompt.contains("estimateMinutes 900"), "a task the patch writes is checked")
    }

    func testRefineConsumesAnnotations() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "reviewer" ? ok(call, "rev", self.review(1)) : self.editingIntegrator(call)
        }
        var tape = try refineTape()
        tape.pendingNotes = [PlanNote(note: "focus on auth")]
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .refine, round: 1, major: false),
                                                                    inputs(config(), tape: tape)))
        XCTAssertEqual(cp.record.annotations.map(\.note), ["focus on auth"])
        XCTAssertTrue(try XCTUnwrap(runner.calls("reviewer").first).prompt.contains("focus on auth"))
    }

    // MARK: - Cross-check refine (coverage spec §4)

    /// Codex reviews as the primary, Claude as the cross-reviewer, Claude integrates. Both
    /// reviewers' prompts say "refinement round", so they are told apart by harness.
    func crossConfig() -> RoundConfig {
        var c = config()
        c.reviewer = Slot(codexA)
        c.crossReviewer = Slot(claudeB)
        c.crossCheck = .firstAndLast
        return c
    }
    let crossRound = PlannedRound(stage: .refine, round: 1, major: false, crossCheck: true)

    func reviewTagged(_ tag: String, _ n: Int) -> String {
        json(ReviewOutput(changes: (0..<n).map { ProposedChange(section: "## Scope", rationale: "\(tag)\($0)", edit: "add \(tag)\($0)") },
                          summary: "\(tag) found \(n)"))
    }

    func clusteringIntegrator(_ call: ScriptedHarnessRunner.Call, clusters: [[Int]]?) -> CommandResult {
        let plan = call.cwd.appendingPathComponent("plan.md")
        let before = (try? String(contentsOf: plan, encoding: .utf8)) ?? ""
        try! (before + "\n## Added\nnew line\n").write(to: plan, atomically: true, encoding: .utf8)
        let n = (try? IntakeJSON.decoder.decode([ProposedChange].self,
                                                from: Data(contentsOf: call.cwd.appendingPathComponent("changes.json"))))?.count ?? 0
        let verdicts = (0..<n).map { ChangeVerdict(index: $0, verdict: .agree) }
        return ok(call, "int", json(IntegrateOutput(agree: n, somewhat: 0, disagree: 0, notes: "applied",
                                                    verdicts: verdicts, clusters: clusters)))
    }

    func testCrossCheckRunsBothReviewersAndStoresTheRecord() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            switch call.role {
            case "reviewer": return call.executable == "codex" ? ok(call, "p", self.reviewTagged("a", 3)) : ok(call, "c", self.reviewTagged("b", 2))
            default: return self.clusteringIntegrator(call, clusters: [[0, 1], [9, 9]])
            }
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(crossRound, inputs(crossConfig(), tape: try refineTape())))
        XCTAssertEqual(runner.calls("reviewer").count, 2)
        XCTAssertEqual(Set(runner.calls("reviewer").map(\.executable)), ["codex", "claude"])
        XCTAssertEqual(cp.record.slots.map(\.role), ["reviewer", "crossReviewer", "integrator"])
        XCTAssertEqual(cp.record.changeCount, 5)
        let record = try IntakeJSON.decoder.decode(CrossCheckRecord.self, from: XCTUnwrap(files[CrossCheckRecord.fileName]))
        XCTAssertEqual(record.families, [.codex, .claude])
        XCTAssertEqual(record.proposers.count, 5)
        XCTAssertEqual(record.clusters, [[0, 1]], "cleaned: the out-of-range pair is dropped")
        XCTAssertEqual(record.blindOrderSeed, cp.id)
        let stored = try IntakeJSON.decoder.decode([ProposedChange].self, from: XCTUnwrap(files["changes.json"]))
        XCTAssertEqual(stored.count, 5)
        for (change, p) in zip(stored, record.proposers) { XCTAssertTrue(change.rationale.hasPrefix(p == 0 ? "a" : "b")) }
        XCTAssertNotNil(files["verdicts.json"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.runDirectory("refine-1-crossReviewer").path))
    }

    /// The integrator is handed the blind list and the clustered schema; no proposer shows.
    func testCrossCheckIntegratorIsBlindAndClustered() async throws {
        let seen = LockedBox<(changes: String, schema: String)>()
        let runner = ScriptedHarnessRunner { [unowned self] call in
            switch call.role {
            case "reviewer": return call.executable == "codex" ? ok(call, "p", self.reviewTagged("a", 2)) : ok(call, "c", self.reviewTagged("b", 2))
            default:
                let changes = try! String(contentsOf: call.cwd.appendingPathComponent("changes.json"), encoding: .utf8)
                let schemaDir = self.store.runDirectory("refine-1-integrator")
                let schema = (try? String(contentsOf: schemaDir.appendingPathComponent("schema.json"), encoding: .utf8)) ?? ""
                seen.set((changes, schema))
                return self.clusteringIntegrator(call, clusters: nil)
            }
        }
        _ = try checkpoint(try await executor(runner).run(crossRound, inputs(crossConfig(), tape: try refineTape())))
        let got = try XCTUnwrap(seen.value)
        XCTAssertFalse(got.changes.contains("proposer"))
        XCTAssertFalse(got.changes.contains("codex") || got.changes.contains("claude"))
        XCTAssertTrue(got.schema.contains("clusters"))
        XCTAssertTrue(try XCTUnwrap(runner.calls("integrator").first).prompt.contains("same underlying issue"))
    }

    /// Review Focus 2: an integrator that answers without clusters still lands the round.
    func testCrossCheckWithoutClustersStillLands() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            switch call.role {
            case "reviewer": return ok(call, "r", self.reviewTagged(call.executable == "codex" ? "a" : "b", 1))
            default: return self.editingIntegrator(call)   // plain IntegrateOutput, no clusters key
            }
        }
        let (_, files) = try checkpoint(try await executor(runner).run(crossRound, inputs(crossConfig(), tape: try refineTape())))
        XCTAssertNil(try IntakeJSON.decoder.decode(CrossCheckRecord.self, from: XCTUnwrap(files[CrossCheckRecord.fileName])).clusters)
    }

    func testCrossReviewerFailureDegradesToASingleReview() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            switch call.role {
            case "reviewer": return call.executable == "codex" ? ok(call, "p", self.review(2)) : failed("rate limit exceeded")
            default: return self.editingIntegrator(call)
            }
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(crossRound, inputs(crossConfig(), tape: try refineTape())))
        XCTAssertNil(files[CrossCheckRecord.fileName])
        XCTAssertEqual(cp.record.slots.first { $0.role == "crossReviewer" }?.status, .failed)
        XCTAssertEqual(cp.record.changeCount, 2)
        XCTAssertFalse(try XCTUnwrap(runner.calls("integrator").first).prompt.contains("same underlying issue"))
    }

    func testPrimaryFallbackToTheOtherFamilyIsRecordedAsSameFamily() async throws {
        var cfg = crossConfig()
        cfg.reviewer = Slot(codexA, fallback: claudeB)
        let runner = ScriptedHarnessRunner { [unowned self] call in
            switch call.role {
            case "reviewer": return call.executable == "codex" ? failed("boom") : ok(call, "c", self.review(1))
            default: return self.clusteringIntegrator(call, clusters: nil)
            }
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(crossRound, inputs(cfg, tape: try refineTape())))
        XCTAssertEqual(cp.record.slots.first { $0.role == "reviewer" }?.status, .substituted)
        XCTAssertEqual(try IntakeJSON.decoder.decode(CrossCheckRecord.self, from: XCTUnwrap(files[CrossCheckRecord.fileName])).families,
                       [.claude, .claude])
    }

    /// Review Focus 3: both reviewers found nothing, so there is no integrator, but the record is kept.
    func testCrossCheckWhereNobodyFindsAnything() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "reviewer" ? ok(call, "r", self.review(0)) : failed("the integrator must not run")
        }
        let (_, files) = try checkpoint(try await executor(runner).run(crossRound, inputs(crossConfig(), tape: try refineTape())))
        XCTAssertTrue(runner.calls("integrator").isEmpty)
        XCTAssertEqual(try IntakeJSON.decoder.decode(CrossCheckRecord.self, from: XCTUnwrap(files[CrossCheckRecord.fileName])).proposers, [])
    }

    func testANonCrossCheckRoundIsUnchanged() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "reviewer" ? ok(call, "r", self.review(1)) : self.editingIntegrator(call)
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .refine, round: 2, major: false),
                                                                        inputs(crossConfig(), tape: try refineTape())))
        XCTAssertEqual(runner.calls("reviewer").count, 1)
        XCTAssertEqual(cp.record.slots.map(\.role), ["reviewer", "integrator"])
        XCTAssertNil(files[CrossCheckRecord.fileName])
    }

    func testSketchCurrentPlanIsDraftZero() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "reviewer" ? ok(call, "rev", self.review(1)) : self.editingIntegrator(call)
        }
        var tape = Tape()
        try seed(&tape, .draft, files: ["drafts/0.md": draftPlan])
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .refine, round: 1, major: false),
                                                                        inputs(config(), tape: tape)))
        let reviewer = try XCTUnwrap(runner.calls("reviewer").first)
        XCTAssertTrue(reviewer.prompt.contains(store.checkpointDirectory(1).appendingPathComponent("drafts/0.md").path))
        XCTAssertEqual(text(files["plan.md"]), draftPlan + "\n## Added\nnew line\n")
        XCTAssertEqual(cp.record.linesAdded, 3)
    }

    // MARK: - Encode / polish

    let existingPre = Precondition(status: "open", assignee: nil)
    func changeSetReply(pre: Precondition, extra: [ChangeOp] = [], observedAt: Date = Date(timeIntervalSince1970: 0)) -> String {
        json(ChangeSetOutput(changeSet: ChangeSet(graphObservedAt: observedAt,
                                                  ops: [.editBead(id: "fd-1", set: FieldSet(title: "Renamed"), pre: pre, delivery: nil)] + extra),
                             summary: "encoded"))
    }
    let newBead = ChangeOp.createBead(NewBead(tempId: "t1", title: "New", description: "d"))
    func patchReply(_ patch: ChangeSetPatch) -> String { json(ChangeSetPatchOutput(patch: patch, summary: "polished")) }

    // MARK: - Seat results

    /// Each seat leaves `runs/<run>/result.json` the moment its own output parses, so its row
    /// shows what it did while the rest of the round is still running — not only once the whole
    /// round's checkpoint lands.
    func testDraftersWriteTheirResultAsTheyFinish() async throws {
        let runner = ScriptedHarnessRunner { call in
            call.model == "A" ? failed("Error: 401 Unauthorized") : ok(call, "s", json(DraftOutput(plan: "# P\n\n- One\n- Two\n")))
        }
        let cfg = config(drafters: [Slot(codexA, fallback: claudeB), Slot(claudeB)])
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true), inputs(cfg)))
        XCTAssertNil(store.seatResult(run: "draft-0-drafter-0"), "the attempt that failed produced nothing")
        XCTAssertEqual(store.seatResult(run: "draft-0-drafter-0-fallback"), SeatResult(kind: .draft, linesAdded: 4))
        XCTAssertEqual(store.seatResult(run: "draft-0-drafter-1"), SeatResult(kind: .draft, linesAdded: 4))
    }

    func testReviewerAndIntegratorWriteTheirResults() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            switch call.role {
            case "synthesizer":
                return ok(call, "syn", json(ReviewOutput(changes: [
                    ProposedChange(section: "## 2. Scope", rationale: "r", edit: "e"),
                    ProposedChange(section: "## 4. Dispatch", rationale: "r", edit: "e"),
                    ProposedChange(section: "## 2. Scope", rationale: "r", edit: "e"),
                ], summary: "three")))
            default: return self.editingIntegrator(call)
            }
        }
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                    inputs(config(), tape: try synthesisTape())))
        XCTAssertEqual(store.seatResult(run: "synthesis-0-synthesizer"),
                       SeatResult(kind: .reviewer, changeCount: 3, sections: ["## 2. Scope", "## 4. Dispatch"]),
                       "each section once, in the order proposed")
        XCTAssertEqual(store.seatResult(run: "synthesis-0-integrator"),
                       SeatResult(kind: .integrator, sections: cp.record.sectionsChanged, agree: 1, somewhat: 1, disagree: 0,
                                  linesAdded: 3, linesRemoved: 0))
    }

    /// A change-set seat's result sits on the run whose change set was accepted — the
    /// correction when there was one — and counts what the checkpoint counts.
    func testChangeSetSeatsWriteTheirOpCount() async throws {
        let encoder = ScriptedHarnessRunner { [unowned self] call in
            call.role == "encoder" ? ok(call, "enc-1", self.changeSetReply(pre: Precondition(status: "closed", assignee: nil)))
                : ok(call, "enc-1", self.changeSetReply(pre: self.existingPre, extra: [self.newBead]))
        }
        _ = try checkpoint(try await executor(encoder).run(PlannedRound(stage: .encode, round: 0, major: true),
                                                           inputs(config(), tape: try refineTape())))
        XCTAssertNil(store.seatResult(run: "encode-0-encoder"), "its change set failed validation")
        XCTAssertEqual(store.seatResult(run: "encode-0-encoder-correction"), SeatResult(kind: .changeSet, ops: 2))

        let polisher = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch(add: [self.newBead])))
        }
        let (cp, _) = try checkpoint(try await executor(polisher).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                      inputs(config(), tape: try polishTape())))
        XCTAssertEqual(store.seatResult(run: "polish-1-polisher"), SeatResult(kind: .changeSet, ops: cp.record.changeCount))
    }

    func testEncodeValidatesAndRetriesOnce() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "encoder" ? ok(call, "enc-1", self.changeSetReply(pre: Precondition(status: "closed", assignee: nil)))
                : ok(call, "enc-1", self.changeSetReply(pre: self.existingPre))
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .encode, round: 0, major: true),
                                                                        inputs(config(), tape: try refineTape())))
        let cs = try ChangeSet.decode(try XCTUnwrap(files["changeset.json"]))
        XCTAssertEqual(cs.graphObservedAt, now, "FD's clock, not the agent's")
        XCTAssertEqual(text(files["plan.md"]), draftPlan)
        XCTAssertEqual(cp.record.slots.map(\.status), [.ok])
        let correction = try XCTUnwrap(runner.calls("correction").first)
        XCTAssertEqual(runner.calls("correction").count, 1)
        XCTAssertEqual(Array(correction.arguments.prefix(2)), ["exec", "resume"])
        XCTAssertTrue(correction.arguments.contains("enc-1"))
        XCTAssertTrue(correction.arguments.contains("model_reasoning_effort=high") && correction.model == "A")
        XCTAssertTrue(correction.prompt.contains("fd-1"))
        XCTAssertEqual(correction.prompt, RoundPrompts.changeSetCorrection(
            errors: [.preconditionMismatch("fd-1")], observedAt: now), "the change-set correction, not triage's")
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appendingPathComponent("graph.json").path))
        let saved = try IntakeJSON.decoder.decode(GraphSnapshot.self, from: try XCTUnwrap(files["graph.json"]))
        XCTAssertEqual(saved.beads["fd-1"]?.status, "open", "the checkpoint keeps the graph encode validated against")
        XCTAssertTrue(try XCTUnwrap(runner.calls("encoder").first).prompt.contains(work.appendingPathComponent("graph.json").path))
    }

    // MARK: - Visuals (P2a V4)

    let visualPlan = "# Plan\n\n## Scope\nOne\n\n```fd-visual id=pairing\nPairing handshake\n```\n"
    func citing(_ id: String) -> ChangeOp {
        .createBead(NewBead(tempId: "t1", title: "New", description: "d", visualRefs: [VisualRef(visualID: id, states: ["default"])]))
    }

    /// A plan with no visuals validates against `Set()`, not nil: a cited id is dropped with a
    /// warning on the round's note, never a correction or a pause (final-review ruling A-I2).
    func testEncodeDropsACitedVisualThePlanDoesNotHave() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "enc-1", self.changeSetReply(pre: self.existingPre, extra: [self.citing("ghost")]))
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .encode, round: 0, major: true),
                                                                        inputs(config(), tape: try refineTape())))
        XCTAssertEqual(cp.record.slots.map(\.status), [.ok])
        XCTAssertTrue(runner.calls("correction").isEmpty)
        XCTAssertTrue(cp.record.note?.contains("no longer cites ghost") == true, cp.record.note ?? "nil")
        let cs = try ChangeSet.decode(try XCTUnwrap(files["changeset.json"]))
        guard case .createBead(let b) = cs.ops.last else { return XCTFail("\(cs.ops)") }
        XCTAssertEqual(b.visualRefs, [])
        XCTAssertFalse(try XCTUnwrap(runner.calls("encoder").first).prompt.contains("Visuals in this plan"),
                       "no catalogue for a plan with none")
    }

    /// A stored visual in the head plan is in encode's catalogue, and a task citing it validates.
    func testEncodeGetsTheVisualsCatalogueAndMayCiteIt() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "enc", self.changeSetReply(pre: self.existingPre, extra: [self.citing("pairing")]))
        }
        let tape = try refineTape()
        try writeUserEdits(visualPlan, checkpoint: 2)
        try VisualDiskFixture.install(store, id: "pairing")
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .encode, round: 0, major: true),
                                                                        inputs(config(), tape: tape)))
        XCTAssertEqual(cp.record.slots.map(\.status), [.ok])
        XCTAssertTrue(runner.calls("correction").isEmpty)
        let encoder = try XCTUnwrap(runner.calls("encoder").first)
        XCTAssertTrue(encoder.prompt.contains("Visuals in this plan"), encoder.prompt)
        XCTAssertTrue(encoder.prompt.contains("`pairing` — sequence: Pairing handshake"), encoder.prompt)
        let cs = try ChangeSet.decode(try XCTUnwrap(files["changeset.json"]))
        guard case .createBead(let b) = cs.ops.last else { return XCTFail("\(cs.ops)") }
        XCTAssertEqual(b.visualRefs?.map(\.visualID), ["pairing"])
    }

    /// A polish patch is held to the same rule: a visual the plan does not have is dropped, not
    /// sent back.
    func testAPolishPatchCitingAnUnknownVisualDropsIt() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol-1", self.patchReply(ChangeSetPatch(add: [self.citing("ghost")])))
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                        inputs(config(), tape: try polishTape())))
        XCTAssertEqual(cp.record.slots.map(\.status), [.ok])
        XCTAssertTrue(runner.calls("correction").isEmpty)
        let cs = try ChangeSet.decode(try XCTUnwrap(files["changeset.json"]))
        guard case .createBead(let b) = cs.ops.last else { return XCTFail("\(cs.ops)") }
        XCTAssertEqual(b.visualRefs, [])
    }

    /// Polish reads the same catalogue encode does, and is told a null `visualRefs` in a
    /// `replace` keeps the task's refs, so a polisher never strips them by leaving the field out.
    func testPolishGetsTheVisualsCatalogue() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch(add: [self.citing("pairing")])))
        }
        let tape = try polishTape()
        let head = try XCTUnwrap(tape.head?.id)
        try writeUserEdits(visualPlan, checkpoint: head)
        try VisualDiskFixture.install(store, id: "pairing")
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                    inputs(config(), tape: tape)))
        XCTAssertEqual(cp.record.slots.map(\.status), [.ok])
        XCTAssertTrue(runner.calls("correction").isEmpty, "a cited visual of the plan validates")
        let prompt = try XCTUnwrap(runner.calls("polisher").first).prompt
        XCTAssertTrue(prompt.contains("`pairing` — sequence: Pairing handshake"), prompt)
        XCTAssertTrue(prompt.contains("null keeps"), prompt)
    }

    func testEncodeSecondFailurePauses() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "enc", self.changeSetReply(pre: Precondition(status: "closed", assignee: nil)))
        }
        let (d, rec) = try paused(try await executor(runner).run(PlannedRound(stage: .encode, round: 0, major: true),
                                                                 inputs(config(), tape: try refineTape())))
        XCTAssertEqual(d.category, .invalidOutput)
        XCTAssertTrue(d.detail.contains("fd-1"), d.detail)
        XCTAssertEqual(runner.calls("encoder").count + runner.calls("correction").count, 2)
        XCTAssertEqual(rec.slots.first?.status, .failed)
    }

    let encodeObservedAt = Date(timeIntervalSince1970: 1_789_000_000)
    func polishTape() throws -> Tape {
        var tape = try refineTape()
        let cs = ChangeSet(graphObservedAt: encodeObservedAt,
                           ops: [.editBead(id: "fd-1", set: FieldSet(title: "Renamed"), pre: existingPre, delivery: nil)])
        let graph = GraphSnapshot(beads: ["fd-1": BeadSnapshot(id: "fd-1", title: "Existing", status: "open")])
        try seed(&tape, .encode, files: ["changeset.json": String(decoding: try cs.encoded(), as: UTF8.self), "plan.md": draftPlan,
                                         "graph.json": json(graph)])
        return tape
    }

    /// A tape whose encode predates the saved snapshot must still move: pausing would write no
    /// checkpoint, so the planner would hand back this same polish round and ⏯ would loop on the
    /// same pause forever. Read the graph once, and save it for later rounds to carry forward.
    func testPolishWithNoEncodeGraphReadsTheGraphFreshOnceAndSavesIt() async throws {
        var tape = try refineTape()
        let cs = ChangeSet(graphObservedAt: encodeObservedAt,
                           ops: [.editBead(id: "fd-1", set: FieldSet(title: "Renamed"), pre: existingPre, delivery: nil)])
        try seed(&tape, .encode, files: ["changeset.json": String(decoding: try cs.encoded(), as: UTF8.self), "plan.md": draftPlan])
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch(add: [self.newBead])))
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                        inputs(config(), tape: tape)))
        XCTAssertEqual(runner.calls.filter { $0.executable == "br" && $0.arguments.first == "list" }.count, 1)
        let saved = try IntakeJSON.decoder.decode(GraphSnapshot.self, from: try XCTUnwrap(files["graph.json"]))
        XCTAssertEqual(saved.beads["fd-1"]?.status, "open")
        XCTAssertTrue(cp.record.note?.contains("no encode graph snapshot; read the graph fresh") ?? false, cp.record.note ?? "nil")
        XCTAssertEqual(try ChangeSet.decode(try XCTUnwrap(files["changeset.json"])).graphObservedAt, now,
                       "stamped with the read it was actually validated against")
    }

    /// Drift after encode is release's job: polish validates against the graph encode saw, so a
    /// bead that has since moved must not pause a polisher that kept its `pre` as told.
    func testBeadChangedAfterEncodeDoesNotPausePolish() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch(add: [self.newBead])))
        }
        runner.graphList = #"{"issues":[{"id":"fd-1","title":"Existing","status":"in_progress","assignee":"someone","labels":[]}]}"#
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                        inputs(config(), tape: try polishTape())))
        XCTAssertEqual(cp.record.slots.map(\.status), [.ok])
        XCTAssertTrue(runner.calls("correction").isEmpty)
        XCTAssertFalse(runner.calls.contains { $0.executable == "br" }, "polish never re-reads the live graph")
        XCTAssertEqual(try ChangeSet.decode(try XCTUnwrap(files["changeset.json"])).graphObservedAt, encodeObservedAt)
        let carried = try IntakeJSON.decoder.decode(GraphSnapshot.self, from: try XCTUnwrap(files["graph.json"]))
        XCTAssertEqual(carried.beads["fd-1"]?.status, "open")
        let polisher = try XCTUnwrap(runner.calls("polisher").first)
        XCTAssertTrue(polisher.prompt.contains(work.appendingPathComponent("graph.json").path))
    }

    /// A patch naming an op the change set doesn't have goes back to the same session once,
    /// with the problem listed, and the corrected patch is applied to the same base.
    func testABadPatchIsCorrectedOnceInTheSameSession() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "polisher" ? ok(call, "pol-1", self.patchReply(ChangeSetPatch(remove: [7])))
                : ok(call, "pol-1", self.patchReply(ChangeSetPatch(add: [self.newBead])))
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                        inputs(config(), tape: try polishTape())))
        XCTAssertEqual(cp.record.slots.map(\.status), [.ok])
        let correction = try XCTUnwrap(runner.calls("correction").first)
        XCTAssertEqual(correction.prompt, RoundPrompts.patchCorrection(
            problems: ["index 7 is not in the change set (its ops are numbered 0 to 0)"],
            changeSetFile: work.appendingPathComponent("changeset.json").path))
        XCTAssertTrue(correction.arguments.contains("pol-1"), "resumed, not a new session")
        let cs = try ChangeSet.decode(try XCTUnwrap(files["changeset.json"]))
        XCTAssertEqual(cs.ops.count, 2, "the base op, kept as it was, plus the added one")
        XCTAssertEqual(store.seatResult(run: "polish-1-polisher-correction"), SeatResult(kind: .changeSet, ops: 1))
    }

    /// An op the patch doesn't name is the previous op exactly — the guarantee the whole-set
    /// reply never had.
    func testPolishKeepsEveryOpThePatchDoesNotName() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch(add: [self.newBead])))
        }
        let (_, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                       inputs(config(), tape: try polishTape())))
        let cs = try ChangeSet.decode(try XCTUnwrap(files["changeset.json"]))
        XCTAssertEqual(cs.ops.first, .editBead(id: "fd-1", set: FieldSet(title: "Renamed"), pre: existingPre, delivery: nil))
        XCTAssertEqual(cs.graphObservedAt, encodeObservedAt)
    }

    /// A polish round's size is its ops changed; the dependency-edge share of that is kept on
    /// its own, since "dependencies stabilizing" is the signal polish convergence leans on most.
    func testPolishRecordsEdgeChurnSeparatelyFromOpsChanged() async throws {
        let edge = ChangeOp.addEdge(from: .new("t1"), to: .existing("fd-1"), kind: .blocks)
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch(add: [self.newBead, edge])))
        }
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                    inputs(config(), tape: try polishTape())))
        XCTAssertEqual(cp.record.changeCount, 2, "the new bead and the new edge")
        XCTAssertEqual(cp.record.edgesChanged, 1)
    }

    /// A record written before `edgesChanged` existed decodes with none, and one that has it
    /// round-trips.
    func testRoundRecordEdgesChangedIsOptionalOnDisk() throws {
        let old = Data(#"{"slots":[],"changeCount":3,"linesAdded":0,"linesRemoved":0,"sectionsChanged":[],"annotations":[]}"#.utf8)
        XCTAssertNil(try IntakeJSON.decoder.decode(RoundRecord.self, from: old).edgesChanged)
        let rec = RoundRecord(changeCount: 3, edgesChanged: 2)
        XCTAssertEqual(try IntakeJSON.decoder.decode(RoundRecord.self, from: IntakeJSON.encoder.encode(rec)), rec)
    }

    func testPolishKeepsExistingOpPreconditionsOrFails() async throws {
        // Keeps `pre` and adds one bead: accepted, one op changed.
        let good = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch(add: [self.newBead])))
        }
        let (cp, files) = try checkpoint(try await executor(good).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                      inputs(config(), tape: try polishTape())))
        XCTAssertEqual(cp.record.changeCount, 1)
        XCTAssertEqual(try ChangeSet.decode(try XCTUnwrap(files["changeset.json"])).ops.count, 2)
        XCTAssertNotNil(files["plan.md"])
        let polisher = try XCTUnwrap(good.calls("polisher").first)
        XCTAssertTrue(polisher.prompt.contains(work.appendingPathComponent("changeset.json").path))
        let numbered = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(contentsOf: work.appendingPathComponent("changeset.json"))) as? [String: Any])
        XCTAssertEqual((numbered["ops"] as? [[String: Any]])?.map { $0["index"] as? Int }, [0],
                       "work/changeset.json is the CURRENT change set the polisher revises, each op under its index")

        // Rewrites the existing op's `pre`, twice: paused, never accepted.
        let bad = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch(replace: [.init(index: 0, op: .editBead(
                id: "fd-1", set: FieldSet(title: "Renamed"), pre: Precondition(status: "in_progress", assignee: "me"), delivery: nil))])))
        }
        let (d, _) = try paused(try await executor(bad).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                           inputs(config(), tape: try polishTape())))
        XCTAssertEqual(d.category, .invalidOutput)
        XCTAssertTrue(d.detail.contains("fd-1"), d.detail)
        XCTAssertEqual(bad.calls("correction").count, 1)
    }

    // MARK: - Your review / Revise (spec §7.5)

    /// The reviewer's amended set: the encoded edit (locked: the reviewer edited it) and a new task.
    var amended: ChangeSet {
        ChangeSet(graphObservedAt: encodeObservedAt, ops: [
            .editBead(id: "fd-1", set: FieldSet(title: "Renamed by you"), pre: existingPre, delivery: nil), newBead,
        ])
    }
    let sentBack = Revision(number: 1, note: "Split the new task in two", chosen: ["new:t1"], locked: [0],
                            droppedSignatures: [.addEdge(from: .new("t1"), to: .existing("fd-1"), kind: .blocks)])
    let reviewGraph = GraphSnapshot(beads: ["fd-1": BeadSnapshot(id: "fd-1", title: "Existing", status: "open")])

    /// Polish has landed and the review sent back `sentBack`; its files wait in `revisions/1/`.
    func sentBackTape() throws -> Tape {
        var tape = try polishTape()
        let dir = store.revisionDirectory(1)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try amended.encoded().write(to: dir.appendingPathComponent("changeset.json"))
        try Data(json(reviewGraph).utf8).write(to: dir.appendingPathComponent("graph.json"))
        TapePlanner.apply(.revise(sentBack), to: &tape)
        return tape
    }

    /// `sentBackTape` with the review checkpoint landed: what the Revise round reads.
    func reviewedTape() throws -> Tape {
        var tape = try sentBackTape()
        try seed(&tape, .yourReview, round: 1, files: ["changeset.json": String(decoding: try amended.encoded(), as: UTF8.self),
                                                       "graph.json": json(reviewGraph), "plan.md": draftPlan])
        return tape
    }

    func testYourReviewCheckpointCopiesFilesNoAgent() async throws {
        let runner = ScriptedHarnessRunner { _ in failed("no agent runs in a review checkpoint") }
        var tape = try sentBackTape()
        tape.pendingNotes = [.legacy("keep it small", index: 0)]
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .yourReview, round: 1, major: false),
                                                                        inputs(config(), tape: tape)))
        XCTAssertTrue(runner.calls.isEmpty, "\(runner.calls.map(\.executable))")
        XCTAssertEqual(cp.stage, .yourReview)
        XCTAssertEqual(cp.round, 1)
        XCTAssertFalse(cp.major)
        XCTAssertEqual(try ChangeSet.decode(try XCTUnwrap(files["changeset.json"])), amended)
        XCTAssertEqual(try IntakeJSON.decoder.decode(GraphSnapshot.self, from: try XCTUnwrap(files["graph.json"])), reviewGraph)
        XCTAssertEqual(text(files["plan.md"]), draftPlan, "the plan rides along, as on every later checkpoint")
        XCTAssertEqual(cp.record.note, sentBack.note)
        XCTAssertEqual(cp.record.slots, [])
        XCTAssertEqual(cp.record.changeCount, 2, "the edited op and the added task, against the encoded set")
        XCTAssertEqual(cp.record.annotations, [], "notes are for the Revise round's agent, not consumed here")
    }

    func testYourReviewWithoutItsFilesPauses() async throws {
        var tape = try polishTape()
        TapePlanner.apply(.revise(sentBack), to: &tape)
        let (d, _) = try paused(try await executor(ScriptedHarnessRunner { _ in failed("x") })
            .run(PlannedRound(stage: .yourReview, round: 1, major: false), inputs(config(), tape: tape)))
        XCTAssertEqual(d.category, .harnessError)
    }

    func testReviseUsesEncoderWithoutPolisher() async throws {
        let split = ChangeOp.createBead(NewBead(tempId: "t2", title: "Second half", description: "d"))
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "rev-1", self.patchReply(ChangeSetPatch(
                replace: [.init(index: 1, op: .createBead(NewBead(tempId: "t1", title: "First half", description: "d")))],
                add: [split])))
        }
        var cfg = config()
        cfg.polisher = nil
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .revise, round: 1, major: true),
                                                                        inputs(cfg, tape: try reviewedTape())))
        let seat = try XCTUnwrap(runner.calls("polisher").first)
        XCTAssertEqual(seat.executable, "codex")
        XCTAssertEqual(seat.model, codexA.model)
        XCTAssertEqual(cp.record.slots.map(\.role), ["encoder"])
        XCTAssertTrue(runner.calls("correction").isEmpty)
        let cs = try ChangeSet.decode(try XCTUnwrap(files["changeset.json"]))
        XCTAssertEqual(cs.ops.first, amended.ops[0], "the reviewer's edit is kept exactly")
        XCTAssertEqual(cs.ops.count, 3)
        XCTAssertEqual(cs.graphObservedAt, encodeObservedAt)
        XCTAssertEqual(cp.record.changeCount, 2)
        XCTAssertNotNil(files["plan.md"])
        XCTAssertNotNil(files["graph.json"])

        // The prompt is the Revise prompt: the note, the chosen task with its fields, and the lock.
        XCTAssertTrue(seat.prompt.contains("Reviewer requests"), seat.prompt)
        XCTAssertTrue(seat.prompt.contains(sentBack.note), seat.prompt)
        XCTAssertTrue(seat.prompt.contains("`new:t1`") && seat.prompt.contains("New"), seat.prompt)
        XCTAssertTrue(seat.prompt.contains(work.appendingPathComponent("changeset.json").path), seat.prompt)
        XCTAssertTrue(seat.prompt.contains("locked"), seat.prompt)
        XCTAssertTrue(seat.prompt.contains("Dropped by the reviewer — do not add back:\n- {"), seat.prompt)
        XCTAssertTrue(seat.prompt.contains(#""to":"fd-1""#), "the dropped link, spelled as an op")
    }

    func testReviseUsesThePolisherWhenThereIsOne() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "rev-1", self.patchReply(ChangeSetPatch(remove: [1])))
        }
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .revise, round: 1, major: true),
                                                                    inputs(config(), tape: try reviewedTape())))
        XCTAssertEqual(runner.calls("polisher").first?.model, claudeB.model)
        XCTAssertEqual(cp.record.slots.map(\.role), ["polisher"])
    }

    func testReviseLockedPatchGetsOneCorrectionThenFails() async throws {
        let touchLocked = ChangeSetPatch(replace: [.init(index: 0, op: .editBead(
            id: "fd-1", set: FieldSet(title: "Mine now"), pre: existingPre, delivery: nil))])
        let runner = ScriptedHarnessRunner { [unowned self] call in ok(call, "rev-1", self.patchReply(touchLocked)) }
        let tape = try reviewedTape()
        let review = store.checkpointDirectory(try XCTUnwrap(tape.head?.id))
        let before = try Data(contentsOf: review.appendingPathComponent("changeset.json"))
        let (d, rec) = try paused(try await executor(runner).run(PlannedRound(stage: .revise, round: 1, major: true),
                                                                 inputs(config(), tape: tape)))
        XCTAssertEqual(d.category, .invalidOutput)
        XCTAssertTrue(d.detail.contains("you edited"), d.detail)
        XCTAssertFalse(d.detail.contains("index") || d.detail.contains("reviewer"), d.detail)
        XCTAssertEqual(runner.calls("polisher").count, 1)
        let correction = try XCTUnwrap(runner.calls("correction").first)
        XCTAssertEqual(runner.calls("correction").count, 1, "one correction turn, then the round fails")
        XCTAssertTrue(correction.arguments.contains("rev-1"), "resumed, not a new session")
        XCTAssertEqual(correction.prompt, RoundPrompts.patchCorrection(
            problems: ReviseScope(revision: sentBack, base: amended).problems(touchLocked).map(\.message),
            changeSetFile: work.appendingPathComponent("changeset.json").path))
        XCTAssertEqual(rec.slots.last?.status, .failed)
        XCTAssertEqual(try Data(contentsOf: review.appendingPathComponent("changeset.json")), before, "the review checkpoint is intact")
    }

    /// The one correction turn hears every problem at once: the scope's and the patch's own.
    func testReviseCorrectionListsScopeAndPatchProblemsTogether() async throws {
        let bad = ChangeSetPatch(remove: [0, 9])
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "correction" ? ok(call, "rev-1", self.patchReply(ChangeSetPatch()))
                : ok(call, "rev-1", self.patchReply(bad))
        }
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .revise, round: 1, major: true),
                                                          inputs(config(), tape: try reviewedTape())))
        let correction = try XCTUnwrap(runner.calls("correction").first)
        XCTAssertEqual(correction.prompt, RoundPrompts.patchCorrection(
            problems: ReviseScope(revision: sentBack, base: amended).problems(bad).map(\.message)
                + ["index 9 is not in the change set (its ops are numbered 0 to 1)"],
            changeSetFile: work.appendingPathComponent("changeset.json").path))
    }

    /// Re-adding what the reviewer dropped is refused, and a corrected patch lands.
    func testReviseReaddingADroppedOpIsCorrected() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "correction" ? ok(call, "rev-1", self.patchReply(ChangeSetPatch()))
                : ok(call, "rev-1", self.patchReply(ChangeSetPatch(add: [self.sentBack.droppedSignatures[0]])))
        }
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .revise, round: 1, major: true),
                                                                        inputs(config(), tape: try reviewedTape())))
        XCTAssertEqual(runner.calls("correction").count, 1)
        XCTAssertEqual(try ChangeSet.decode(try XCTUnwrap(files["changeset.json"])), amended)
        XCTAssertEqual(cp.record.changeCount, 0)
    }

    // MARK: - Shadow graph + bv analytics (Task 7b wiring)

    /// A shadow builds successfully (`project/.beads` exists): FD itself runs the three `bv`
    /// robot reports against it — never the agent — writes each to `work/bv-*.json`, and the
    /// prompt names those files. No claude argv anywhere carries a `bv` allow, scoped or not.
    func testPolishBuildsShadowRunsBvItselfAndPointsThePromptAtTheFiles() async throws {
        try makeProjectBeads()
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch()))
        }
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                     inputs(config(), tape: try polishTape())))
        XCTAssertEqual(cp.record.slots.map(\.status), [.ok])
        XCTAssertFalse(cp.record.note?.contains("unavailable") ?? false, cp.record.note ?? "nil")

        // `shadow.build`'s return value IS the `.beads` directory — that's the path `bv --db`
        // takes (it accepts either form); `br --db` always takes the `beads.db` FILE inside it.
        let shadowBeads = work.appendingPathComponent("shadow/.beads", isDirectory: true)
        let dbFilePath = shadowBeads.appendingPathComponent("beads.db").path
        let insightsPath = work.appendingPathComponent("bv-insights.json").path
        let planPath = work.appendingPathComponent("bv-plan.json").path
        let priorityPath = work.appendingPathComponent("bv-priority.json").path

        let polisher = try XCTUnwrap(runner.calls("polisher").first)
        XCTAssertTrue(polisher.prompt.contains(insightsPath), polisher.prompt)
        XCTAssertTrue(polisher.prompt.contains(planPath), polisher.prompt)
        XCTAssertTrue(polisher.prompt.contains(priorityPath), polisher.prompt)
        XCTAssertFalse(hasBvAllow(polisher.arguments),
                       "claude polisher argv must never carry a bv allow: \(polisher.arguments)")
        for call in runner.calls where call.executable == "claude" {
            XCTAssertFalse(hasBvAllow(call.arguments), "\(call.role): \(call.arguments)")
        }

        let bvCalls = runner.calls.filter { $0.executable == "bv" }
        XCTAssertEqual(bvCalls.map { $0.arguments[2] }.sorted(), ["--robot-insights", "--robot-plan", "--robot-priority"])
        for call in bvCalls {
            XCTAssertEqual(call.arguments[0], "--db")
            XCTAssertEqual(call.arguments[1], shadowBeads.path)
            XCTAssertNotEqual(call.cwd.standardizedFileURL.path, project.standardizedFileURL.path,
                              "bv ran with cwd = project: \(call.arguments)")
        }
        for path in [insightsPath, planPath, priorityPath] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), path)
        }

        let shadowCalls = runner.calls.filter { $0.executable == "br" && $0.arguments.first == "--db" }
        XCTAssertFalse(shadowCalls.isEmpty)
        for call in shadowCalls {
            XCTAssertEqual(call.arguments[1], dbFilePath)
            XCTAssertNotEqual(call.cwd.standardizedFileURL.path, project.standardizedFileURL.path,
                              "argv \(call.arguments) ran with cwd = project")
        }
    }

    /// No `.beads` under `project` at all: `ShadowGraph.build` fails before issuing any `br`
    /// or `bv` call, but the round still runs to completion (the shadow is an aid, not a gate)
    /// and the failure is folded into the checkpoint's note rather than pausing the round.
    func testShadowBuildFailureStillRunsPolishAndRecordsNote() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch()))
        }
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                     inputs(config(), tape: try polishTape())))
        XCTAssertEqual(cp.record.slots.map(\.status), [.ok])
        XCTAssertTrue(cp.record.note?.contains("shadow graph unavailable") ?? false, cp.record.note ?? "nil")
        let polisher = try XCTUnwrap(runner.calls("polisher").first)
        XCTAssertFalse(polisher.prompt.contains("bv-insights.json"), "no analytics guidance when the shadow build fails")
        XCTAssertFalse(runner.calls.contains { $0.executable == "br" }, "copyBeads fails before any br call runs")
        XCTAssertFalse(runner.calls.contains { $0.executable == "bv" }, "no bv run without a shadow to run it against")
    }

    /// The shadow builds, but `bv` itself fails (e.g. not on PATH, or a genuine error): the
    /// round still runs to completion, the failure note replaces the analytics rather than
    /// pausing anything, and the prompt carries no analytics guidance.
    func testBvFailureStillRunsPolishAndRecordsNote() async throws {
        try makeProjectBeads()
        let runner = ScriptedHarnessRunner { [unowned self] call in
            ok(call, "pol", self.patchReply(ChangeSetPatch()))
        }
        runner.bvExitCode = 1
        runner.bvStdout = "database not found"
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .polish, round: 1, major: true),
                                                                     inputs(config(), tape: try polishTape())))
        XCTAssertEqual(cp.record.slots.map(\.status), [.ok])
        XCTAssertTrue(cp.record.note?.contains("bv analytics unavailable") ?? false, cp.record.note ?? "nil")
        let polisher = try XCTUnwrap(runner.calls("polisher").first)
        XCTAssertFalse(polisher.prompt.contains("bv-insights.json"), "no analytics guidance when bv itself fails")
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("bv-insights.json").path))
    }

    /// No claude seat, anywhere in the round system — polish family or not — ever carries a
    /// `bv` allow. A scoped `Bash(bv --db <shadow> *)` would still match `bv`'s write flags on
    /// the same invocation, so FD runs `bv` itself instead (see the tests above) and no seat is
    /// ever granted it at all.
    func testNoClaudeArgvAnywhereEverAllowsBv() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "reviewer" ? ok(call, "rev", self.review(1)) : self.editingIntegrator(call)
        }
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .refine, round: 1, major: false),
                                                           inputs(config(), tape: try refineTape())))
        let claudeCalls = runner.calls.filter { $0.executable == "claude" }
        XCTAssertFalse(claudeCalls.isEmpty)
        for call in claudeCalls {
            XCTAssertFalse(hasBvAllow(call.arguments), "\(call.role): \(call.arguments)")
        }
    }

    // MARK: - Run layout

    func testEveryRunHasRunJSONWithPid() async throws {
        final class Seen: @unchecked Sendable { var preSpawn: [RunRecord?] = [] }
        let seen = Seen()
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "synthesizer" ? ok(call, "syn", self.review(1)) : self.editingIntegrator(call)
        }
        runner.onCall = { call in
            // Before `onSpawn`: run.json already exists, with no pid yet.
            let url = call.runDirectory!.appendingPathComponent("run.json")
            seen.preSpawn.append(try? IntakeJSON.decoder.decode(RunRecord.self, from: Data(contentsOf: url)))
        }
        let cfg = config(integrator: codexA)
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                          inputs(cfg, tape: try synthesisTape())))
        XCTAssertEqual(seen.preSpawn.count, 2)
        for pre in seen.preSpawn { XCTAssertNotNil(pre); XCTAssertNil(pre?.pid) }
        for (name, session) in [("synthesis-0-synthesizer", "syn"), ("synthesis-0-integrator", "int-1")] {
            let dir = store.runDirectory(name)
            let run = try IntakeJSON.decoder.decode(RunRecord.self, from: Data(contentsOf: dir.appendingPathComponent("run.json")))
            XCTAssertNotNil(run.pid, name)
            XCTAssertGreaterThan(run.pid ?? 0, 4000, name)
            XCTAssertEqual(run.sessionID, session)
            XCTAssertEqual(run.exitCode, 0)
            XCTAssertEqual(run.finished, now)
            XCTAssertFalse(try Data(contentsOf: dir.appendingPathComponent("stdout")).isEmpty, name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("stderr").path), name)
        }
        XCTAssertTrue(runner.calls.filter { $0.executable != "br" }.allSatisfy(\.processGroup))
    }

    /// `runs/<run>/stdout` grows while the child runs and `activity.json` exists from the start,
    /// so the app can show a seat mid-turn; at exit the file is the whole stream exactly once
    /// and the activity is the stream's fold, finished.
    func testSeatStreamsStdoutAndActivityWhileItRuns() async throws {
        final class Streaming: CommandRunner, @unchecked Sendable {
            let inner: ScriptedHarnessRunner
            var midStream: (stdout: String, activity: SeatActivity?)?
            init(_ inner: ScriptedHarnessRunner) { self.inner = inner }
            func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
                     processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
                try await inner.run(executable: executable, arguments: arguments, cwd: cwd, environment: environment,
                                    processGroup: processGroup, onSpawn: onSpawn)
            }
            func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
                     processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?,
                     onStdout: (@Sendable (Data) -> Void)?) async throws -> CommandResult {
                let result = try await run(executable: executable, arguments: arguments, cwd: cwd,
                                           environment: environment, processGroup: processGroup, onSpawn: onSpawn)
                guard executable == "codex", let i = arguments.firstIndex(of: "--output-schema") else {
                    if !result.stdout.isEmpty { onStdout?(result.stdout) }
                    return result
                }
                let dir = URL(fileURLWithPath: arguments[i + 1]).deletingLastPathComponent()
                let command = Data((#"{"type":"item.started","item":{"type":"command_execution","command":"/bin/zsh -lc \"sed -n '1,9p' README.md\""}}"# + "\n").utf8)
                onStdout?(command)
                midStream = (String(decoding: (try? Data(contentsOf: dir.appendingPathComponent("stdout"))) ?? Data(), as: UTF8.self),
                             try? IntakeJSON.decoder.decode(SeatActivity.self, from: Data(contentsOf: dir.appendingPathComponent("activity.json"))))
                onStdout?(result.stdout)
                return CommandResult(stdout: command + result.stdout, stderr: result.stderr, exitCode: result.exitCode)
            }
        }
        let runner = Streaming(ScriptedHarnessRunner { call in ok(call, "s", json(DraftOutput(plan: "# P"))) })
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true), inputs(config())))

        let mid = try XCTUnwrap(runner.midStream)
        XCTAssertTrue(mid.stdout.contains("sed -n"), "the first event is on disk before the child exits")
        XCTAssertEqual(mid.activity?.finished, false, "activity.json is written at start")
        let dir = store.runDirectory("draft-0-drafter-0")
        let stdout = try Data(contentsOf: dir.appendingPathComponent("stdout"))
        XCTAssertEqual(stdout.split(separator: 0x0A).count, 3, "command + thread.started + agent_message, each once")
        let activity = try IntakeJSON.decoder.decode(SeatActivity.self, from: Data(contentsOf: dir.appendingPathComponent("activity.json")))
        XCTAssertTrue(activity.finished)
        XCTAssertNil(activity.error)
        XCTAssertEqual(activity.action, ActivityAction(verb: "Reading", object: "README.md"))
        XCTAssertEqual(activity.footprint, [".": 1])
    }

    /// A stream that fails to write must not leave run.json looking like a child still alive.
    /// (stdout is written live from before the spawn; stderr is still written at exit.)
    func testRunJSONIsFinishedEvenWhenAStreamWriteFails() async throws {
        let runner = ScriptedHarnessRunner { call in ok(call, "s", json(DraftOutput(plan: "# P"))) }
        runner.onCall = { call in
            // A directory where the stderr file goes: the write after exit fails.
            try? FileManager.default.createDirectory(at: call.runDirectory!.appendingPathComponent("stderr"),
                                                     withIntermediateDirectories: true)
        }
        let (d, _) = try paused(try await executor(runner).run(PlannedRound(stage: .draft, round: 0, major: true), inputs(config())))
        XCTAssertEqual(d.category, .harnessError)
        let run = try IntakeJSON.decoder.decode(RunRecord.self, from: Data(contentsOf:
            store.runDirectory("draft-0-drafter-0").appendingPathComponent("run.json")))
        XCTAssertNotNil(run.pid)
        XCTAssertEqual(run.finished, now)
        XCTAssertEqual(run.exitCode, 0)
    }

    /// A real `sleep 30` stands in for every harness child, through `SystemCommandRunner`'s own
    /// process-group path: ⏹ must reach it, not leave it running after the round is gone.
    func testCancellationKillsChildren() async throws {
        final class Sleeper: CommandRunner, @unchecked Sendable {
            let real = SystemCommandRunner()
            let lock = NSLock()
            var pid: Int32?, processGroup: Bool?
            func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
                     processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
                if executable == "br" {
                    let out = arguments.first == "list" ? #"{"issues":[]}"# : #"{"components":[]}"#
                    return CommandResult(stdout: Data(out.utf8), stderr: "", exitCode: 0)
                }
                lock.withLock { self.processGroup = processGroup }
                return try await real.run(executable: "sleep", arguments: ["30"], cwd: cwd,
                                          environment: ["PATH": "/usr/bin:/bin"], processGroup: processGroup,
                                          onSpawn: { [self] p in lock.withLock { pid = p }; onSpawn?(p) })
            }
            var spawned: Int32? { lock.lock(); defer { lock.unlock() }; return pid }
        }
        let sleeper = Sleeper()
        let ex = executor(sleeper)
        let ins = inputs(config())
        let task = Task { try await ex.run(PlannedRound(stage: .draft, round: 0, major: true), ins) }
        var waited = 0
        while sleeper.spawned == nil, waited < 100 { try await Task.sleep(nanoseconds: 50_000_000); waited += 1 }
        let pid = try XCTUnwrap(sleeper.spawned)
        XCTAssertEqual(sleeper.processGroup, true)
        XCTAssertEqual(kill(pid, 0), 0, "the child is running before ⏹")

        let cancelledAt = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("expected CancellationError") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        while kill(pid, 0) == 0, Date().timeIntervalSince(cancelledAt) < 20 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        // Against the child's 30 s sleep: it died of ⏹, not by running out.
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 20)
    }
}

// MARK: - Human edits (plan.user.md)

extension RoundExecutorTests {
    var editedPlan: String { "# Plan\n\n## Scope\nOne, but only on macOS\n" }

    func writeUserEdits(_ markdown: String, checkpoint: Int) throws {
        try Data(markdown.utf8).write(to: store.userEditsURL(checkpoint: checkpoint))
    }

    /// The head's edited layer is the plan the reviewer is pointed at and the integrator
    /// starts from, and both seats are told the edits are authoritative, with the diff.
    func testRefineReadsTheHeadsEffectivePlanAndCarriesTheEdits() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "reviewer" ? ok(call, "rev", self.review(1)) : self.editingIntegrator(call)
        }
        let tape = try refineTape()
        try writeUserEdits(editedPlan, checkpoint: 2)
        let (cp, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .refine, round: 1, major: false),
                                                                        inputs(config(), tape: tape)))
        XCTAssertEqual(text(files["plan.md"]), editedPlan + "\n## Added\nnew line\n", "built on the edited plan")
        let reviewer = try XCTUnwrap(runner.calls("reviewer").first)
        XCTAssertTrue(reviewer.prompt.contains(store.userEditsURL(checkpoint: 2).path), reviewer.prompt)
        for p in [reviewer.prompt, try XCTUnwrap(runner.calls("integrator").first).prompt] {
            XCTAssertTrue(p.contains("These edits are authoritative: keep them unless a note explicitly asks otherwise."), p)
            XCTAssertTrue(p.contains("-One\n+One, but only on macOS"), p)
        }
        XCTAssertFalse(cp.record.note?.contains("edited lines") ?? false, "the integrator kept the edit")
        XCTAssertEqual(try String(contentsOf: store.checkpointDirectory(2).appendingPathComponent("plan.md"), encoding: .utf8),
                       draftPlan, "the generated layer is never modified")
    }

    /// An integrator that rewrites the human's line lands the round — warn, don't pause.
    func testRoundThatChangesEditedLinesWarnsInItsRecord() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            guard call.role == "integrator" else { return ok(call, "rev", self.review(1)) }
            let plan = call.cwd.appendingPathComponent("plan.md")
            try! "# Plan\n\n## Scope\nOne, everywhere\n".write(to: plan, atomically: true, encoding: .utf8)
            return ok(call, "int", json(IntegrateOutput(agree: 1, somewhat: 0, disagree: 0, notes: "applied")))
        }
        let tape = try refineTape()
        try writeUserEdits(editedPlan, checkpoint: 2)
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .refine, round: 1, major: false),
                                                                    inputs(config(), tape: tape)))
        XCTAssertTrue(cp.record.note?.contains("1 of your edited lines was changed by this round.") ?? false,
                      cp.record.note ?? "nil")
    }

    /// Synthesis builds on the draft checkpoint's effective plan — the human's edit of the
    /// first draft — and still sees the other drafts.
    func testSynthesisBuildsOnTheEditedDraft() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "synthesizer" ? ok(call, "syn", self.review(1)) : self.editingIntegrator(call)
        }
        let tape = try synthesisTape()
        try writeUserEdits(editedPlan, checkpoint: 1)
        let (_, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .synthesis, round: 0, major: true),
                                                                       inputs(config(), tape: tape)))
        XCTAssertEqual(text(files["plan.md"]), editedPlan + "\n## Added\nnew line\n")
        let synth = try XCTUnwrap(runner.calls("synthesizer").first).prompt
        XCTAssertTrue(synth.contains("The draft at \(store.userEditsURL(checkpoint: 1).path) (yours to revise)"), synth)
        XCTAssertTrue(synth.contains(store.checkpointDirectory(1).appendingPathComponent("drafts/1.md").path))
        XCTAssertTrue(synth.contains("These edits are authoritative"))
    }

    /// Encode copies the effective plan into its own checkpoint, so the edits become plan.
    func testEncodeCarriesTheEditedPlanForward() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in ok(call, "enc", self.changeSetReply(pre: self.existingPre)) }
        let tape = try refineTape()
        try writeUserEdits(editedPlan, checkpoint: 2)
        let (_, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .encode, round: 0, major: true),
                                                                       inputs(config(), tape: tape)))
        XCTAssertEqual(text(files["plan.md"]), editedPlan)
        XCTAssertTrue(try XCTUnwrap(runner.calls("encoder").first).prompt.contains("These edits are authoritative"))
    }

    /// Only the head's effective plan feeds a round: an edit to an older checkpoint is stored
    /// but changes nothing.
    func testEditToANonHeadCheckpointFeedsNothing() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "reviewer" ? ok(call, "rev", self.review(1)) : self.editingIntegrator(call)
        }
        let tape = try refineTape()
        try writeUserEdits(editedPlan, checkpoint: 1)
        let (_, files) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .refine, round: 1, major: false),
                                                                       inputs(config(), tape: tape)))
        XCTAssertEqual(text(files["plan.md"]), draftPlan + "\n## Added\nnew line\n")
        XCTAssertFalse(try XCTUnwrap(runner.calls("reviewer").first).prompt.contains("authoritative"))
    }

    /// Anchored notes reach the prompt as the numbered list, and the round records every note
    /// it consumed — anchors included.
    func testAnchoredNotesReachThePromptAndTheRecord() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "reviewer" ? ok(call, "rev", self.review(1)) : self.editingIntegrator(call)
        }
        var tape = try refineTape()
        let note = PlanNote(kind: .mustChange, note: "say which platforms",
                            anchor: NoteAnchor(checkpoint: 2, quote: "One", section: "## Scope", prefix: "## Scope\n", suffix: "\n"))
        tape.pendingNotes = [note, PlanNote(note: "keep it small")]
        let (cp, _) = try checkpoint(try await executor(runner).run(PlannedRound(stage: .refine, round: 1, major: false),
                                                                    inputs(config(), tape: tape)))
        XCTAssertEqual(cp.record.annotations, tape.pendingNotes)
        let p = try XCTUnwrap(runner.calls("reviewer").first).prompt
        XCTAssertTrue(p.contains("1. [must change] in section \"## Scope\":\n   > One\n   This must change: say which platforms"), p)
        XCTAssertTrue(p.contains("The human steering this plan says:\n- keep it small"), p)
    }

    /// A note written on the drafts (checkpoint 1), read by a round whose plan is the synthesis
    /// (checkpoint 2), names the version its quote is from; a note on the plan being read doesn't.
    func testANoteFromAnEarlierVersionNamesItsVersionInThePrompt() async throws {
        let runner = ScriptedHarnessRunner { [unowned self] call in
            call.role == "reviewer" ? ok(call, "rev", self.review(1)) : self.editingIntegrator(call)
        }
        var tape = try refineTape()
        let early = PlanNote(kind: .question, note: "why", anchor: NoteAnchor(checkpoint: 1, quote: "One", section: "## Scope"))
        let current = PlanNote(kind: .comment, note: "fine", anchor: NoteAnchor(checkpoint: 2, quote: "Two", section: "## Scope"))
        tape.pendingNotes = [early, current]
        _ = try checkpoint(try await executor(runner).run(PlannedRound(stage: .refine, round: 1, major: false),
                                                          inputs(config(), tape: tape)))
        let p = try XCTUnwrap(runner.calls("reviewer").first).prompt
        XCTAssertTrue(p.contains("   > One\n   (Quoted from the Draft · Round 0 version of the plan"), p)
        XCTAssertEqual(p.components(separatedBy: "Quoted from the").count, 2, "only the note from the earlier version says so")
    }
}
