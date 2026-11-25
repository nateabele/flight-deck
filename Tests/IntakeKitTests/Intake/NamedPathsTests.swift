import Darwin
import XCTest
import IntakeKit

/// `NamedPaths`: the files a request names outside its project, found at submission; and what an
/// allowed intake carries to every planning seat (read-only).
final class NamedPathsTests: XCTestCase {
    private var root: URL!
    private var project: URL { root.appendingPathComponent("project", isDirectory: true) }
    private var elsewhere: URL { root.appendingPathComponent("elsewhere", isDirectory: true) }
    private var home: URL { root.appendingPathComponent("home", isDirectory: true) }

    override func setUpWithError() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("fd-named-paths-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        // Resolved, so a path compares equal to what the detection reports (`/var` → `/private/var`).
        root = URL(fileURLWithPath: try XCTUnwrap(realpath(made.path, nil).map { p in defer { free(p) }; return String(cString: p) }),
                   isDirectory: true)
        for dir in [project, elsewhere, home] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    private func file(_ url: URL, _ text: String = "x") throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func outside(_ intent: String) -> [String] {
        NamedPaths.outside(intent: intent, project: project.path, home: home.path)
    }

    // MARK: - Detection

    func testAnExistingFileOutsideTheProjectIsFound() throws {
        let context = try file(elsewhere.appendingPathComponent("history/CONTEXT.md"))
        XCTAssertEqual(outside("Read \(context.path) first, then plan."), [context.path])
    }

    func testAPathInsideTheProjectIsFine() throws {
        let inside = try file(project.appendingPathComponent("Sources/a.swift"))
        XCTAssertEqual(outside("Change \(inside.path) and \(project.path)"), [])
    }

    func testAPathThatDoesNotExistIsNoFileReference() {
        XCTAssertEqual(outside("Add GET /api/v1/users and /var/nope/missing.md, see ~/nothing-here.txt"), [])
    }

    func testARelativePathIsIgnored() throws {
        try file(project.appendingPathComponent("Sources/a.swift"))
        XCTAssertEqual(outside("Edit Sources/a.swift and ../elsewhere and ./x"), [])
    }

    func testATildePathIsExpandedAgainstTheHome() throws {
        let notes = try file(home.appendingPathComponent("Notes/context.md"))
        XCTAssertEqual(outside("See ~/Notes/context.md."), [notes.path])
    }

    func testPunctuationQuotesAndMarkdownAroundAPathAreNotPartOfIt() throws {
        let a = try file(elsewhere.appendingPathComponent("a.md"))
        let b = try file(elsewhere.appendingPathComponent("b.md"))
        let c = try file(elsewhere.appendingPathComponent("c.md"))
        let d = try file(elsewhere.appendingPathComponent("d.md"))
        let e = try file(elsewhere.appendingPathComponent("e.md"))
        let intent = """
            Read `\(a.path)`, then "\(b.path)"; also (\(c.path)).
            - \(d.path):
            - [the notes](\(e.path))
            """
        XCTAssertEqual(outside(intent), [a, b, c, d, e].map(\.path))
    }

    func testALineSuffixNamesTheFileItPointsAt() throws {
        let a = try file(elsewhere.appendingPathComponent("a.swift"))
        XCTAssertEqual(outside("The bug is at \(a.path):42:7 for sure"), [a.path])
    }

    func testAPathGluedToAWordOrAURLIsNotOne() throws {
        try file(elsewhere.appendingPathComponent("plan"))
        XCTAssertEqual(outside("Use https://example.com\(elsewhere.path)/plan or and/or \(elsewhere.path.dropFirst())/plan"), [])
    }

    func testADirectoryIsFoundAndAFileInsideItAddsNothingNew() throws {
        let inner = try file(elsewhere.appendingPathComponent("docs/guide.md"))
        XCTAssertEqual(outside("Read \(elsewhere.appendingPathComponent("docs").path)/ and \(inner.path)"),
                       [elsewhere.appendingPathComponent("docs").path, inner.path])
    }

    func testEachPathIsReportedOnceInTheOrderNamed() throws {
        let a = try file(elsewhere.appendingPathComponent("a.md"))
        let b = try file(elsewhere.appendingPathComponent("b.md"))
        XCTAssertEqual(outside("\(b.path) then \(a.path) then \(b.path)"), [b.path, a.path])
    }

    func testALinkOutOfTheProjectIsOutsideAndALinkIntoItIsInside() throws {
        let target = try file(elsewhere.appendingPathComponent("real.md"))
        let inside = try file(project.appendingPathComponent("in.md"))
        let out = project.appendingPathComponent("link-out.md")
        let into = elsewhere.appendingPathComponent("link-in.md")
        try FileManager.default.createSymbolicLink(at: out, withDestinationURL: target)
        try FileManager.default.createSymbolicLink(at: into, withDestinationURL: inside)
        XCTAssertEqual(outside("See \(out.path)"), [target.path], "the project's own link leads out: the real path is granted")
        XCTAssertEqual(outside("See \(into.path)"), [], "a link from elsewhere into the project is the project's")
    }

    func testTheDiskTheUsersFolderAndDevicesAreNeverAGrant() {
        XCTAssertEqual(outside("Look at / and /Users and /dev/null and /Volumes"), [])
    }

    // MARK: - The refusal and the grant

    func testTheRefusalListsEachPathAndHowToResubmit() {
        let message = NamedPaths.refusalMessage(["/a/one.md", "/b/two"])
        XCTAssertTrue(message.contains("\n  /a/one.md\n  /b/two\n"), message)
        XCTAssertTrue(message.hasSuffix("Resubmit with --allow-named-paths to let planning read these paths read-only."), message)
        XCTAssertEqual(NamedPaths.refusalCode, "named_paths_outside")
    }

    func testPathsSplitIntoFoldersAndFiles() throws {
        let doc = try file(elsewhere.appendingPathComponent("doc.md"))
        let split = NamedPaths.split([elsewhere.path, doc.path, "/no/such/thing"])
        XCTAssertEqual(split.folders.map(\.path), [elsewhere.path])
        XCTAssertEqual(split.files.map(\.path), [doc.path])
    }

    func testThePromptNamesTheGrantedPathsAndIsEmptyWithoutAny() {
        XCTAssertEqual(NamedPaths.promptSection([]), "")
        XCTAssertTrue(NamedPaths.promptSection(["/a/one.md"]).contains("- /a/one.md"))
    }

    // MARK: - Coding

    func testTheGrantRoundTripsAndAnIntakeWithoutItDecodesAsNone() throws {
        var intake = Intake(projectPath: "/p", intent: "x")
        XCTAssertEqual(intake.namedPaths, [])
        let plain = String(decoding: try IntakeJSON.encoder.encode(intake), as: UTF8.self)
        XCTAssertFalse(plain.contains("namedPaths"), "omitted when empty")
        XCTAssertEqual(try IntakeJSON.decoder.decode(Intake.self, from: Data(plain.utf8)).namedPaths, [])

        intake.namedPaths = ["/a/one.md", "/b"]
        let data = try IntakeJSON.encoder.encode(intake)
        XCTAssertEqual(try IntakeJSON.decoder.decode(Intake.self, from: data), intake)
        XCTAssertEqual(try IntakeJSON.decoder.decode(Intake.self, from: data).namedPaths, ["/a/one.md", "/b"])
    }

    // MARK: - What a seat carries

    func testARequestsDirectoryFlagNamesAFilesParentOnceAndTheSandboxKeepsTheFile() throws {
        let doc = try file(elsewhere.appendingPathComponent("doc.md"))
        let request = HeadlessRequest(agent: .claude, model: "m", effort: "high", cwd: project,
                                      readableDirs: [elsewhere], prompt: "P", schemaFile: root.appendingPathComponent("s.json"),
                                      schemaJSON: "{}", resumeSessionID: nil, readableFiles: [doc])
        XCTAssertEqual(request.addDirectories.map(\.path), [elsewhere.path])
        let policy = AgentSandboxPolicy(request)
        XCTAssertEqual(policy.readableFiles, [doc])
        XCTAssertEqual(policy.readable, [project, elsewhere], "the file is not widened to its folder")
        XCTAssertEqual(policy.writable, [])
    }

    func testEveryPlanningSeatOfAnAllowedIntakeReadsTheNamedPathsAndIsToldSo() async throws {
        let doc = try file(elsewhere.appendingPathComponent("doc.md"))
        let docs = elsewhere.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let store = TapeStore(intakeDirectory: root.appendingPathComponent("intake"))
        var intake = Intake(projectPath: project.path, intent: "Plan from \(doc.path) and \(docs.path)")
        intake.namedPaths = [doc.path, docs.path]
        let codex = ModelChoice(agent: .codex, model: "A", effort: "high")
        let claude = ModelChoice(agent: .claude, model: "B", effort: "medium")
        let config = RoundConfig(drafters: [Slot(codex), Slot(claude)], synthesizer: Slot(codex, persona: .arbiter),
                                 reviewer: Slot(claude), integrator: claude, encoder: codex, polisher: claude,
                                 refinementCap: 2, polishCap: 1, freshEyesAndDedup: false, defaultPlay: .step, customized: false)
        let runner = ScriptedHarnessRunner { call in ok(call, "s-\(call.model!)", json(DraftOutput(plan: "# From \(call.model!)"))) }
        let inputs = RoundInputs(intake: intake, config: config, tape: Tape(), store: store, project: project,
                                 environment: ["PATH": "/usr/bin:/bin"], now: { Date(timeIntervalSince1970: 1_790_000_000) })
        let executor = RoundExecutor(runner: runner, graphReader: GraphReader(runner: runner, environment: [:]),
                                     userHome: home, sandbox: .disabled)
        _ = try await executor.run(PlannedRound(stage: .draft, round: 0, major: true), inputs)

        let seats = runner.calls("drafter")
        XCTAssertEqual(seats.count, 2)
        for seat in seats {
            let args = seat.arguments
            // codex's own read-only sandbox reads anywhere, so it takes no folder flag; claude's tools do.
            if seat.executable == "claude" {
                let added = args.indices.filter { args[$0] == "--add-dir" }.map { args[$0 + 1] }
                XCTAssertTrue(added.contains(docs.path), "the folder, as itself \(added)")
                XCTAssertTrue(added.contains(elsewhere.path), "the file's parent, for the CLI's own folder flag \(added)")
            }
            XCTAssertTrue(args.contains { $0.contains("- \(doc.path)") && $0.contains("read-only") }, "\(seat.executable): the prompt lists it")
        }
    }

    func testAnIntakeWithNoGrantAddsNothing() async throws {
        let store = TapeStore(intakeDirectory: root.appendingPathComponent("intake"))
        let claude = ModelChoice(agent: .claude, model: "B", effort: "medium")
        let config = RoundConfig(drafters: [Slot(claude)], synthesizer: Slot(claude, persona: .arbiter), reviewer: Slot(claude),
                                 integrator: claude, encoder: claude, polisher: claude, refinementCap: 2, polishCap: 1,
                                 freshEyesAndDedup: false, defaultPlay: .step, customized: false)
        let runner = ScriptedHarnessRunner { call in ok(call, "s", json(DraftOutput(plan: "# P"))) }
        let inputs = RoundInputs(intake: Intake(projectPath: project.path, intent: "x"), config: config, tape: Tape(), store: store,
                                 project: project, environment: ["PATH": "/usr/bin:/bin"], now: { Date() })
        let executor = RoundExecutor(runner: runner, graphReader: GraphReader(runner: runner, environment: [:]),
                                     userHome: home, sandbox: .disabled)
        _ = try await executor.run(PlannedRound(stage: .draft, round: 0, major: true), inputs)
        let args = try XCTUnwrap(runner.calls("drafter").first).arguments
        XCTAssertFalse(args.contains { $0.contains("outside the project") })
        XCTAssertFalse(args.contains(elsewhere.path))
    }

    // MARK: - OpenCode's own permission

    private func permission(_ agent: String, in config: String) throws -> [String: Any] {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any])
        let agents = try XCTUnwrap(object["agent"] as? [String: Any])
        let entry = try XCTUnwrap(agents[agent] as? [String: Any])
        return try XCTUnwrap(entry["permission"] as? [String: Any])
    }

    /// OpenCode reads outside the repo under `external_directory`; naming a file allows exactly
    /// it, a folder allows it and its contents, and nothing about `edit` changes for any agent.
    func testOpenCodeAllowsTheNamedPathsToReadAndNeverToEdit() throws {
        let doc = try file(elsewhere.appendingPathComponent("doc.md"))
        let docs = elsewhere.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let work = root.appendingPathComponent("work", isDirectory: true)
        let config = OpenCodeProfile.configContent(writeDir: work, threadReadable: [work], namedPaths: [doc, docs],
                                                   fileExists: { _ in false })
        let plain = OpenCodeProfile.configContent(writeDir: work, threadReadable: [work], fileExists: { _ in false })
        for agent in [OpenCodeProfile.readOnlyAgent, OpenCodeProfile.integratorAgent, OpenCodeProfile.threadAgent] {
            let rules = try XCTUnwrap(try permission(agent, in: config)["external_directory"] as? [String: String], agent)
            XCTAssertEqual(rules[doc.path], "allow", agent)
            XCTAssertNil(rules["\(doc.path)/*"], "a file is itself, not a folder: \(agent)")
            XCTAssertEqual(rules[docs.path], "allow", agent)
            XCTAssertEqual(rules["\(docs.path)/*"], "allow", agent)
            XCTAssertNil(rules[elsewhere.path], "not the folder beside them: \(agent)")
            XCTAssertFalse(rules.values.contains { $0 != "allow" && rules["*"] == nil }, agent)
            // Write access is exactly what it was without a grant.
            let before = try permission(agent, in: plain)
            XCTAssertEqual(NSDictionary(dictionary: try permission(agent, in: config)).value(forKey: "edit") as? NSDictionary,
                           NSDictionary(dictionary: before).value(forKey: "edit") as? NSDictionary, agent)
        }
        XCTAssertNil(try permission(OpenCodeProfile.readOnlyAgent, in: config)["edit"], "the read-only seat still has no edit")
        let threadRules = try XCTUnwrap(try permission(OpenCodeProfile.threadAgent, in: config)["external_directory"] as? [String: String])
        XCTAssertEqual(threadRules["*"], "deny", "the thread's own deny-all stays")
        XCTAssertNil(try permission(OpenCodeProfile.readOnlyAgent, in: plain)["external_directory"], "no grant, no change")
    }

    func testAnOpenCodeSeatsEnvironmentCarriesTheGrant() throws {
        let doc = try file(elsewhere.appendingPathComponent("doc.md"))
        let request = HeadlessRequest(agent: .opencode, model: "p/m", effort: "", cwd: project, readableDirs: [],
                                      prompt: "P", schemaFile: root.appendingPathComponent("s.json"), schemaJSON: "{}",
                                      resumeSessionID: nil, readableFiles: [doc])
        let command = try HeadlessCommand.build(request, home: home)
        let env = HeadlessCommand.environment(for: command, base: [:], home: home, namedPaths: request.readableFiles)
        let rules = try permission(OpenCodeProfile.readOnlyAgent, in: try XCTUnwrap(env["OPENCODE_CONFIG_CONTENT"]))["external_directory"]
        XCTAssertEqual((rules as? [String: String])?[doc.path], "allow")
    }

    // MARK: - The sandbox

    private func profileArguments(_ policy: AgentSandboxPolicy) throws -> (arguments: [String], launch: AgentLaunch) {
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        let cli = try file(bin.appendingPathComponent("claude"), "#!/bin/sh\nexit 0\n")
        chmod(cli.path, 0o755)
        let sandbox = AgentSandbox(sandboxExecPath: "/usr/bin/sandbox-exec", userHome: home,
                                   tempRoot: root.appendingPathComponent("tmp", isDirectory: true))
        let launch = try sandbox.wrap(("claude", ["-p", "hi"], []), environment: ["PATH": bin.path], cwd: project, policy: policy)
        return (launch.arguments, launch)
    }

    func testTheSandboxGrantsANamedFileAsThatFileAndNeverWritable() throws {
        let doc = try file(elsewhere.appendingPathComponent("doc.md"))
        let (arguments, launch) = try profileArguments(AgentSandboxPolicy(readable: [project], readableFiles: [doc]))
        defer { launch.cleanup() }
        let files = arguments.filter { $0.hasPrefix("FILE_") }
        XCTAssertTrue(files.contains { $0.hasSuffix("=" + doc.path) }, "\(files)")
        XCTAssertFalse(arguments.contains { $0.hasPrefix("READ_") && $0.hasSuffix("=" + elsewhere.path) }, "not its folder")
        XCTAssertFalse(arguments.contains { $0.hasPrefix("WRITE_") && $0.contains(elsewhere.path) })
    }

    /// Under the real `sandbox-exec`: the named file reads, its sibling does not, and nothing writes.
    func testARealSandboxedAgentReadsTheNamedFileAndNothingBesideItNorWritesIt() async throws {
        let doc = try file(elsewhere.appendingPathComponent("doc.md"), "NAMED-OK\n")
        try file(elsewhere.appendingPathComponent("sibling.md"), "SIBLING-SECRET\n")
        let folder = try file(root.appendingPathComponent("shared/inner.md"), "FOLDER-OK\n").deletingLastPathComponent()
        let script = """
            cat \(doc.path)
            cat \(elsewhere.path)/sibling.md && echo SIBLING-READ
            echo x >> \(doc.path) && echo NAMED-WRITTEN
            cat \(folder.path)/inner.md
            echo x >> \(folder.path)/inner.md && echo FOLDER-WRITTEN
            exit 0
            """
        let policy = AgentSandboxPolicy(readable: [project, folder], readableFiles: [doc])
        let launch = try AgentSandbox(userHome: home).wrap(("/bin/sh", ["-c", script], []), environment: ["PATH": "/usr/bin:/bin"],
                                                          cwd: project, policy: policy)
        defer { launch.cleanup() }
        let result = try await SystemCommandRunner().run(executable: launch.executable, arguments: launch.arguments, cwd: project,
                                                         environment: launch.environment, processGroup: true, onSpawn: nil)
        let out = String(decoding: result.stdout, as: UTF8.self) + result.stderr
        XCTAssertTrue(out.contains("NAMED-OK"), out)
        XCTAssertTrue(out.contains("FOLDER-OK"), out)
        XCTAssertFalse(out.contains("SIBLING-SECRET") || out.contains("SIBLING-READ"), out)
        XCTAssertFalse(out.contains("NAMED-WRITTEN") || out.contains("FOLDER-WRITTEN"), out)
        XCTAssertEqual(try String(contentsOf: doc, encoding: .utf8), "NAMED-OK\n")
    }

    // MARK: - The mounts

    func testAReadableFileIsBoundAsItselfReadOnlyAndNeverWritable() throws {
        let doc = try file(elsewhere.appendingPathComponent("doc.md"))
        let mounts = try AgentContainer.mounts(readable: [project.path, doc.path], writable: [], scratch: root.appendingPathComponent("s").path,
                                               userHome: home.path)
        let bound = try XCTUnwrap(mounts.first { $0.target == doc.path })
        XCTAssertEqual(bound.source, doc.path)
        XCTAssertTrue(bound.readOnly)
        XCTAssertTrue(bound.argument.hasSuffix(",readonly"), bound.argument)
        XCTAssertFalse(mounts.contains { $0.target == elsewhere.path }, "not its folder")
    }
}
