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

    func testTheHomeFolderAndEveryFolderAboveItAreTooBroadButAFileInTheHomeIsFine() throws {
        let note = try file(home.appendingPathComponent("context.md"))
        XCTAssertEqual(outside("See \(home.path) and \(root.path) and ~/ and \(root.deletingLastPathComponent().path)"), [])
        XCTAssertEqual(outside("See \(note.path)"), [note.path], "a file directly in the home folder is a grant of that file")
    }

    // MARK: - Never shared

    private func denied(_ intent: String) -> [String] {
        NamedPaths.check(intent: intent, project: project.path, home: home.path).denied.map(\.path)
    }

    func testCredentialFoldersAreDeniedWithAReasonAndNeverReportedAsOutside() throws {
        let ssh = try file(home.appendingPathComponent(".ssh/id_ed25519"))
        let gh = try file(home.appendingPathComponent(".config/gh/hosts.yml"))
        let prefs = try file(home.appendingPathComponent("Library/Preferences/x.plist"))
        let netrc = try file(home.appendingPathComponent(".netrc"))
        let intent = "Read \(ssh.path) \(gh.path) \(prefs.path) \(netrc.path)"
        let found = NamedPaths.check(intent: intent, project: project.path, home: home.path)
        XCTAssertEqual(found.outside, [])
        XCTAssertEqual(Set(found.denied.map(\.path)), Set([ssh, gh, prefs, netrc].map(\.path)))
        XCTAssertTrue(found.denied.allSatisfy { !$0.reason.isEmpty })
    }

    func testAFolderThatHoldsADeniedPathIsDeniedToo() throws {
        try file(home.appendingPathComponent(".config/gh/hosts.yml"))
        let notes = try file(home.appendingPathComponent("Notes/a.md"))
        XCTAssertEqual(denied("See \(home.appendingPathComponent(".config").path)"), [home.appendingPathComponent(".config").path])
        XCTAssertEqual(denied("See \(notes.path)"), [])
        // Flight Deck's own data, and the folder that holds it (a space cannot be typed unquoted into a request, so by the check itself).
        let own = home.appendingPathComponent("Library/Application Support/Flight Deck/state.json")
        XCTAssertNotNil(NamedPaths.denial(of: own.path, home: home.path))
        XCTAssertNotNil(NamedPaths.denial(of: home.appendingPathComponent("Library/Application Support").path, home: home.path))
        XCTAssertNotNil(NamedPaths.denial(of: home.appendingPathComponent("Library").path, home: home.path))
        XCTAssertNil(NamedPaths.denial(of: home.appendingPathComponent("Library/Fonts").path, home: home.path))
    }

    func testTheGrantNeverIncludesADeniedPathOnAnyRuntime() throws {
        let realHome = NSHomeDirectory()
        let key = URL(fileURLWithPath: realHome + "/.ssh/id_ed25519")
        let keys = URL(fileURLWithPath: realHome + "/.ssh", isDirectory: true)
        // The one list every runtime is handed.
        XCTAssertTrue(NamedPaths.split([key.path, keys.path]).files.isEmpty)
        XCTAssertTrue(NamedPaths.split([key.path, keys.path]).folders.isEmpty)
        XCTAssertEqual(NamedPaths.grantable(urls: [key, keys, elsewhere]), [elsewhere])
        // The macOS sandbox, handed the folder as a named one (it rides in `readable`, as the seats pass it).
        let (arguments, launch) = try profileArguments(AgentSandboxPolicy(readable: [project, keys], readableFiles: [key],
                                                                          namedFolders: [keys]))
        defer { launch.cleanup() }
        XCTAssertFalse(arguments.contains { $0.contains(".ssh") }, "\(arguments)")
        // Docker and the VM both mount through `AgentContainer.mounts`, which refuses a named one outright.
        XCTAssertThrowsError(try AgentContainer.mounts(readable: [project.path, keys.path], writable: [], scratch: root.path + "/s",
                                                       userHome: realHome, named: [keys.path]))
        XCTAssertThrowsError(try AgentContainer.mounts(readable: [key.path], writable: [], scratch: root.path + "/s",
                                                       userHome: realHome, named: [key.path]))
    }

    // MARK: - Flight Deck's own grants are not judged by the deny list

    /// Found live (2026-11-25, intake 8FCFB300): the deny list covers Flight Deck's own data, and
    /// every runtime judged ALL readable folders by it, so a seat lost its own intake folder and
    /// codex's `--output-schema` pointed at a `schema.json` it could not see. Every triage failed.
    private var ownTriage: URL {
        URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/Flight Deck/intakes/\(UUID().uuidString)/triage",
            isDirectory: true)
    }

    func testTheSandboxKeepsTheSeatsOwnIntakeFolderAndStillDropsANamedDeniedOne() throws {
        let triage = ownTriage
        let keys = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh", isDirectory: true)
        let policy = AgentSandboxPolicy(readable: [project, triage, keys], namedFolders: [keys])
        XCTAssertEqual(policy.grantedReadable(), [project, triage])
        let (arguments, launch) = try profileArguments(policy)
        defer { launch.cleanup() }
        XCTAssertTrue(arguments.contains { $0.contains(triage.path) }, "the seat reads its own schema.json: \(arguments)")
        XCTAssertFalse(arguments.contains { $0.contains(".ssh") }, "\(arguments)")
    }

    func testAContainerMountsTheSeatsOwnIntakeFolderButRefusesANamedDeniedOne() throws {
        let triage = ownTriage.path
        let mounts = try AgentContainer.mounts(readable: [project.path, triage], writable: [], scratch: root.path + "/s",
                                               userHome: NSHomeDirectory())
        XCTAssertTrue(mounts.contains { $0.source == triage && $0.readOnly }, "\(mounts)")
        XCTAssertThrowsError(try AgentContainer.mounts(readable: [project.path, triage], writable: [], scratch: root.path + "/s",
                                                       userHome: NSHomeDirectory(), named: [triage]),
                             "the same folder, named by a person, is refused")
    }

    func testATriageRequestsPolicyKeepsItsOwnFolderAndMarksOnlyTheNamedOnes() {
        let triage = ownTriage
        let request = HeadlessRequest(agent: .codex, model: "m", effort: "e", cwd: project, readableDirs: [triage, elsewhere],
                                      prompt: "p", schemaFile: triage.appendingPathComponent("schema.json"), schemaJSON: "{}",
                                      resumeSessionID: nil, namedFolders: [elsewhere])
        let policy = AgentSandboxPolicy(request)
        XCTAssertEqual(policy.namedFolders, [elsewhere])
        XCTAssertEqual(policy.grantedReadable(), [project, triage, elsewhere])
    }

    // MARK: - The VM is given copies, not the folder beside the file

    #if !os(Linux) // The VM is Virtualization.framework's.
    func testTheVMGetsReadOnlyCopiesOfNamedFilesAndNotTheirParent() throws {
        let note = try file(home.appendingPathComponent("context.md"), "NOTE\n")
        try file(home.appendingPathComponent("secret.txt"), "SECRET\n")
        let staging = root.appendingPathComponent("scratch/named-files", isDirectory: true)
        try file(staging.appendingPathComponent("stale.txt"))   // an earlier seat's copy
        let staged = try AgentMicroVM.stageNamedFiles([note.path], into: staging)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), ["00-context.md"], "fresh for this seat, only the copy")
        let vmPath = try XCTUnwrap(staged[note.path])
        XCTAssertEqual(vmPath, AgentMicroVM.namedTarget + "/00-context.md")
        XCTAssertEqual(try String(contentsOf: staging.appendingPathComponent("00-context.md"), encoding: .utf8), "NOTE\n")
        let mode = try FileManager.default.attributesOfItem(atPath: staging.appendingPathComponent("00-context.md").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o444)
        // The prompt now names what the VM can read.
        XCTAssertEqual(AgentMicroVM.restage(["-p", "Read \(note.path) please"], staged), ["-p", "Read \(vmPath) please"])
        XCTAssertEqual(AgentMicroVM.restage(["x"], [:]), ["x"])
        // A file directly in the home folder needs no home mount: only the staging folder is shared.
        XCTAssertNoThrow(try AgentContainer.mounts(readable: [project.path], writable: [], scratch: root.path + "/scratch", userHome: home.path))
        // Docker binds the file itself, and that too needs no mount of the home folder.
        XCTAssertEqual(try AgentContainer.mounts(readable: [note.path], writable: [], scratch: root.path + "/scratch", userHome: home.path)
            .map(\.source).filter { $0 == note.path }, [note.path])
    }
    #endif

    // MARK: - Looking is bounded

    func testASlowCheckIsCutOffAndTheSlowPathIsUncheckedNotGuessed() async throws {
        let fast = try file(elsewhere.appendingPathComponent("fast.md"))
        let slow = "/Volumes/Stalled/doc.md"
        let found = await NamedPaths.checkBounded(
            intent: "Read \(fast.path) and \(slow)", project: project.path, home: home.path, timeout: 0.3,
            exists: { path in
                if path.hasPrefix("/Volumes/Stalled") { Thread.sleep(forTimeInterval: 2) }
                return FileManager.default.fileExists(atPath: path)
            },
            mounted: { _ in true })
        XCTAssertEqual(found.unchecked, [slow], "says which path could not be checked")
        XCTAssertEqual(found.outside, [fast.path], "what was looked at in time still counts")
    }

    func testAPathOnAnUnmountedVolumeIsSkippedWithoutLookingAtIt() async throws {
        var looked = false
        let found = NamedPaths.check(intent: "Read /Volumes/Gone/doc.md and /net/host/doc.md", project: project.path, home: home.path,
                                     exists: { _ in looked = true; return true }, mounted: { !$0.hasPrefix("/Volumes") && !$0.hasPrefix("/net") })
        XCTAssertFalse(looked)
        XCTAssertEqual(found, NamedPaths.Detection())
        XCTAssertTrue(NamedPaths.isMounted("/Users/someone/x"))
        XCTAssertFalse(NamedPaths.isMounted("/Volumes/Definitely-Not-Mounted-\(UUID().uuidString)/x"))
    }

    // MARK: - The refusal and the grant

    func testTheRefusalListsEachPathAndHowToResubmit() {
        let message = NamedPaths.refusalMessage(["/a/one.md", "/b/two"])
        XCTAssertTrue(message.contains("\n  /a/one.md\n  /b/two\n"), message)
        XCTAssertTrue(message.contains("Resubmit with --allow-named-paths to let planning read these paths read-only."), message)
        XCTAssertEqual(NamedPaths.paths(inMessage: message), ["/a/one.md", "/b/two"], "the last line is the list, machine-readably")
        XCTAssertFalse(NamedPaths.sentence(of: message).contains("paths: ["))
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
        let run = root.appendingPathComponent("runs/seat", isDirectory: true)
        let request = HeadlessRequest(agent: .claude, model: "m", effort: "high", cwd: project,
                                      readableDirs: [elsewhere], prompt: "P", schemaFile: run.appendingPathComponent("schema.json"),
                                      schemaJSON: "{}", resumeSessionID: nil, readableFiles: [doc])
        XCTAssertEqual(request.addDirectories.map(\.path), [elsewhere.path])
        let policy = AgentSandboxPolicy(request)
        XCTAssertEqual(policy.readableFiles, [doc])
        // The seat's own schema folder is readable (codex reads `--output-schema`); the named file is not widened.
        XCTAssertEqual(policy.readable.map(\.path), [project.path, elsewhere.path, run.path], "the file is not widened to its folder")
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
