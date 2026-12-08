import XCTest
@testable import FlightDeck

/// `scripts/lock-edit.sh`, the pre-edit hook every agent runs, against a stand-in CLI; and the agy
/// plugin that carries a copy of it. The script runs in the user's own tabs too, so most of these
/// are about it doing nothing: an edit is refused only by a CLI that knows how to refuse one.
final class LockEditScriptTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        // A space, because the plugin copy lives under `Application Support`.
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("lock edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func script() throws -> URL {
        let plugin = try XCTUnwrap(ClaudePluginLocation.directory(bundle: Bundle(for: Self.self)))
        return plugin.appendingPathComponent("scripts/lock-edit.sh")
    }

    /// A CLI that records its arguments and its payload, then runs `body`.
    private func stub(_ body: String) throws -> URL {
        let cli = dir.appendingPathComponent("flightdeck")
        try "#!/bin/sh\nprintf '%s\\n' \"$*\" > \"$STUB_DIR/args\"\ncat > \"$STUB_DIR/payload\"\n\(body)\n"
            .write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        return cli
    }

    private func recorded(_ name: String) -> String? {
        try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    private struct Run: Equatable { var status: Int32; var out: String; var err: String }
    private static let allowed = Run(status: 0, out: "", err: "")

    /// Runs the script as a hook runs: by its path, through a shell, the payload on stdin. A write
    /// the script leaves unread fails the test: codex reports that as a failed hook.
    private func run(_ arguments: [String], _ environment: [String: String] = [:],
                     payload: String = #"{"tool_name":"Edit"}"#) throws -> Run {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "\"$0\" \"$@\"", try script().path] + arguments
        process.environment = environment.merging(["PATH": "/usr/bin:/bin", "STUB_DIR": dir.path]) { mine, _ in mine }
        let input = Pipe(), out = Pipe(), err = Pipe()
        process.standardInput = input; process.standardOutput = out; process.standardError = err
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        try? input.fileHandleForReading.close()
        XCTAssertNoThrow(try input.fileHandleForWriting.write(contentsOf: Data(payload.utf8)), "the payload was not read")
        try? input.fileHandleForWriting.close()
        let printed = out.fileHandleForReading.readDataToEndOfFile(), said = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Run(status: process.terminationStatus, out: String(decoding: printed, as: UTF8.self),
                   err: String(decoding: said, as: UTF8.self))
    }

    private func tab(_ cli: URL) -> [String: String] { ["AGENT_NAME": "BlueLake", "FLIGHTDECK_CLI": cli.path] }

    private static let claudeDeny =
        #"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"held"}}"#
    private static let deny = #"{"decision":"deny","reason":"held"}"#

    // MARK: Outside Flight Control

    func testTheScriptShipsExecutable() throws {
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: try script().path))
    }

    /// The stub refuses everything, so a tab that reached it would show.
    func testWithoutAnAgentNameTheCLINeverRuns() throws {
        let cli = try stub("echo '\(Self.deny)'; echo no >&2; exit 2")
        let big = #"{"content":""# + String(repeating: "x", count: 300_000) + #""}"#
        for agent in ["claude", "grok", "gemini"] {
            for environment in [["FLIGHTDECK_CLI": cli.path], ["FLIGHTDECK_CLI": cli.path, "AGENT_NAME": ""]] {
                XCTAssertEqual(try run([agent], environment, payload: big), Self.allowed, agent)
            }
        }
        XCTAssertEqual(try run([], tab(cli)), Self.allowed, "no agent named")
        XCTAssertEqual(try run(["opencode"], tab(cli)), Self.allowed, "an agent with no hook")
        XCTAssertNil(recorded("args"), "the CLI ran")
    }

    /// codex's hook runs in the shared app-server, whose environment is some other tab's.
    func testCodexTakesItsCLIFromTheArgumentsAlone() throws {
        let cli = try stub("echo held >&2; exit 2")
        XCTAssertEqual(try run(["codex"], tab(cli), payload: String(repeating: "x", count: 300_000)), Self.allowed)
        XCTAssertNil(recorded("args"))
        XCTAssertEqual(try run(["codex", cli.path]).status, 2, "and needs no AGENT_NAME")
        XCTAssertEqual(recorded("args"), "lock edit-hook --agent codex\n")
    }

    // MARK: In Flight Control

    func testTheCLIGetsTheAgentAndThePayload() throws {
        let cli = try stub("exit 0")
        let payload = #"{"tool_name":"Write","tool_input":{"file_path":"/p/a b.txt","content":"é\\n\#(String(repeating: "x", count: 300_000))"}}"#
        for agent in ["claude", "grok", "gemini"] {
            XCTAssertEqual(try run([agent], tab(cli), payload: payload), Self.allowed, agent)
            XCTAssertEqual(recorded("args"), "lock edit-hook --agent \(agent)\n")
            XCTAssertEqual(recorded("payload"), payload)
        }
        XCTAssertEqual(try run(["codex", cli.path, "/tmp/a b.sock"], payload: payload), Self.allowed)
        XCTAssertEqual(recorded("args"), "lock edit-hook --agent codex --socket /tmp/a b.sock\n")
        XCTAssertEqual(recorded("payload"), payload)
    }

    func testARefusalReachesTheAgent() throws {
        for (agent, json) in [("claude", Self.claudeDeny), ("grok", Self.deny), ("gemini", Self.deny)] {
            let cli = try stub("echo '\(json)'; echo noise >&2")
            XCTAssertEqual(try run([agent], tab(cli)), Run(status: 0, out: json + "\n", err: ""), agent)
        }
        let cli = try stub("echo noise; printf 'Flight Deck: a.swift is being edited by BlueLake.\\n- Wait for it.\\n' >&2; exit 2")
        XCTAssertEqual(try run(["codex", cli.path]),
                       Run(status: 2, out: "", err: "Flight Deck: a.swift is being edited by BlueLake.\n- Wait for it.\n"))
    }

    /// The status is codex's refusal and nobody else's.
    func testACLIThatExitsTwoStopsOnlyCodex() throws {
        let cli = try stub("echo held >&2; exit 2")
        for agent in ["claude", "grok", "gemini"] { XCTAssertEqual(try run([agent], tab(cli)), Self.allowed, agent) }
        XCTAssertEqual(try run(["codex", cli.path]), Run(status: 2, out: "", err: "held\n"))
    }

    // MARK: A CLI that cannot answer

    /// What a `flightdeck` from before this feature says. For codex its exit 2 would refuse every edit.
    func testAnOlderCLIAllowsEveryEdit() throws {
        let cli = dir.appendingPathComponent("flightdeck")
        // It exits without reading the payload, as a usage error does.
        for text in [#"flightdeck: unknown command "lock""#, #"flightdeck: lock: unknown command "edit-hook""#] {
            try "#!/bin/sh\necho '\(text)' >&2\necho 'Run flightdeck --help to see every command.' >&2\nexit 2\n"
                .write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
            let big = String(repeating: "x", count: 300_000)
            for agent in ["claude", "grok", "gemini"] { XCTAssertEqual(try run([agent], tab(cli), payload: big), Self.allowed, agent) }
            XCTAssertEqual(try run(["codex", cli.path, "/tmp/s.sock"], payload: big), Self.allowed, text)
        }
    }

    func testAMissingCLIAllowsEveryEdit() throws {
        let notExecutable = dir.appendingPathComponent("plain")
        try "#!/bin/sh\nexit 2\n".write(to: notExecutable, atomically: true, encoding: .utf8)
        for path in ["", "/nonexistent/flightdeck", notExecutable.path, dir.path] {
            for agent in ["claude", "grok", "gemini"] {
                XCTAssertEqual(try run([agent], ["AGENT_NAME": "BlueLake", "FLIGHTDECK_CLI": path]), Self.allowed, "\(agent) \(path)")
            }
            XCTAssertEqual(try run(["codex", path]), Self.allowed, path)
        }
        XCTAssertEqual(try run(["claude"], ["AGENT_NAME": "BlueLake"]), Self.allowed, "no FLIGHTDECK_CLI at all")
    }

    /// agy reads `{}` as a refusal and `allow` as an approval, so only a refusal may be printed.
    func testNothingButARefusalIsEverPrinted() throws {
        for body in ["echo '{}'", #"echo '{"decision":"allow"}'"#, "echo", "echo hello", "echo warning >&2",
                     "echo '\(Self.deny)'; exit 1", "kill -9 $$", "exit 69"] {
            let cli = try stub(body)
            for agent in ["claude", "grok", "gemini"] { XCTAssertEqual(try run([agent], tab(cli)), Self.allowed, "\(agent): \(body)") }
            XCTAssertEqual(try run(["codex", cli.path]), Self.allowed, "codex: \(body)")
        }
        // codex calls exit 2 with no reason a broken hook, and says so on screen.
        XCTAssertEqual(try run(["codex", try stub("exit 2").path]), Self.allowed)
    }

    /// A startup file named in the user's environment must not print into a hook's answer.
    func testTheUsersShellStartupFileIsNotRun() throws {
        let startup = dir.appendingPathComponent("startup.sh")
        try "echo hello\n".write(to: startup, atomically: true, encoding: .utf8)
        XCTAssertEqual(try run(["gemini"], ["BASH_ENV": startup.path, "ENV": startup.path]), Self.allowed)
    }

    // MARK: agy

    private func agyHooks(_ home: URL) throws -> [String: Any] {
        let file = home.appendingPathComponent("config/plugins/flightdeck-orientation/hooks.json")
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        return try XCTUnwrap(object["flightdeck"] as? [String: Any])
    }

    func testTheAgyPluginAsksBeforeAnEdit() throws {
        let home = dir.appendingPathComponent("gemini", isDirectory: true)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "t", home: home, editScript: Data(contentsOf: script())), .installed)
        let hooks = try agyHooks(home)
        XCTAssertNotNil(hooks["SessionStart"], "the orientation stays")
        let groups = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0]["matcher"] as? String,
                       "write_file|edit_file|write_to_file|replace_file_content|multi_replace_file_content")
        let handlers = try XCTUnwrap(groups[0]["hooks"] as? [[String: Any]])
        XCTAssertEqual(handlers.count, 1)
        let command = try XCTUnwrap(handlers[0]["command"] as? String)

        // Run as agy runs it: `sh -c`, in the folder that holds hooks.json.
        func edit(_ environment: [String: String]) throws -> Run {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.currentDirectoryURL = home.appendingPathComponent("config/plugins/flightdeck-orientation")
            process.environment = environment.merging(["PATH": "/usr/bin:/bin", "STUB_DIR": dir.path]) { mine, _ in mine }
            let out = Pipe(), err = Pipe()
            process.standardInput = FileHandle.nullDevice; process.standardOutput = out; process.standardError = err
            try process.run()
            let printed = out.fileHandleForReading.readDataToEndOfFile(), said = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return Run(status: process.terminationStatus, out: String(decoding: printed, as: UTF8.self),
                       err: String(decoding: said, as: UTF8.self))
        }
        let cli = try stub("echo '\(Self.deny)'")
        XCTAssertEqual(try edit(["FLIGHTDECK_CLI": cli.path]), Self.allowed, "an agy outside Flight Control")
        XCTAssertNil(recorded("args"))
        XCTAssertEqual(try edit(tab(cli)), Run(status: 0, out: Self.deny + "\n", err: ""))
        XCTAssertEqual(recorded("args"), "lock edit-hook --agent gemini\n")
    }

    func testAnInstalledAgyPluginGainsTheHookAndAnEditedOneIsLeftAlone() throws {
        let home = dir.appendingPathComponent("gemini", isDirectory: true)
        let editScript = try Data(contentsOf: script())
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "t", home: home), .installed)
        XCTAssertNil(try agyHooks(home)["PreToolUse"], "no script, no hook")
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "t", home: home, editScript: editScript), .refreshed)
        XCTAssertNotNil(try agyHooks(home)["PreToolUse"])
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "t", home: home, editScript: editScript), .current)

        let file = home.appendingPathComponent("config/plugins/flightdeck-orientation/hooks.json")
        try Data(#"{"mine":{}}"#.utf8).write(to: file)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "t2", home: home, editScript: editScript), .userEdited)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), #"{"mine":{}}"#)
    }

    func testAnAgyTabInstallsTheHookAndADebugBuildDoesNot() async throws {
        let bundle = Bundle(for: Self.self)
        let home = dir.appendingPathComponent("home", isDirectory: true)
        await AgentOrientation.installForLaunch(agent: .gemini, home: home, bundle: bundle, debugBuild: false)
        XCTAssertNotNil(try agyHooks(home)["PreToolUse"])
        let debug = dir.appendingPathComponent("debug", isDirectory: true)
        await AgentOrientation.installForLaunch(agent: .gemini, home: debug, bundle: bundle, debugBuild: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: debug.path))
    }

    /// A plugin copy from before the hook shipped has no script; the bundle's own is used.
    func testTheScriptIsFoundInTheCopyOrTheBundle() throws {
        let bundle = Bundle(for: Self.self)
        XCTAssertEqual(AgentOrientation.lockEditScript(bundle: bundle, materialized: dir)?.path, try script().path)
        let mine = dir.appendingPathComponent("scripts/lock-edit.sh")
        try FileManager.default.createDirectory(at: mine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: mine, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mine.path)
        XCTAssertEqual(AgentOrientation.lockEditScript(bundle: bundle, materialized: dir)?.path, mine.path)
        XCTAssertNil(AgentOrientation.lockEditScript(bundle: Bundle(for: NSObject.self), materialized: URL(fileURLWithPath: "/nonexistent")))
    }
}
