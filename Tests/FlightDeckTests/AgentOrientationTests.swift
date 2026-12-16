import GuideKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// Flight Deck's skills and session-start orientation, as each non-claude agent receives them.
final class AgentOrientationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentOrientationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func plugin() throws -> URL {
        try XCTUnwrap(ClaudePluginLocation.directory(bundle: Bundle(for: Self.self)))
    }

    // MARK: - The text

    func testTheBundledOrientationIsShortAndNamesTheIndexByItsOwnCommand() throws {
        let text = try XCTUnwrap(AgentOrientation.text(root: try plugin()))
        XCTAssertTrue(text.hasPrefix("You are running in a Flight Deck tab."))
        XCTAssertTrue(text.contains("flightdeck index"))
        XCTAssertFalse(text.lowercased().contains("qartez"))
        XCTAssertLessThanOrEqual(text.split(separator: "\n").count, 8, "it is read at every session start")
    }

    func testTheMaterializedCopyWinsOnlyWhenItCarriesTheOrientation() throws {
        let empty = root.appendingPathComponent("materialized", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        XCTAssertEqual(AgentOrientation.root(bundle: Bundle(for: Self.self), materialized: empty), try plugin())

        let context = empty.appendingPathComponent(AgentOrientation.contextPath)
        try FileManager.default.createDirectory(at: context.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: context)
        XCTAssertEqual(AgentOrientation.root(bundle: Bundle(for: Self.self), materialized: empty), empty)
    }

    // MARK: - OpenCode

    private func decode(_ json: String?) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(json).utf8)) as? [String: Any])
    }

    func testOpenCodeGetsTheSkillsFolderAndTheOrientationFile() throws {
        let object = try decode(AgentOrientation.openCodeConfigContent(existing: nil, root: URL(fileURLWithPath: "/fd/plugin")))
        XCTAssertEqual((object["skills"] as? [String: Any])?["paths"] as? [String], ["/fd/plugin/skills", "/fd/plugin/agent-skills"])
        XCTAssertEqual(object["instructions"] as? [String], ["/fd/plugin/context/session-start.md"])
    }

    func testOpenCodeKeepsWhatTheUsersOwnInlineConfigSaid() throws {
        let existing = #"{"model":"ollama/qwen","instructions":["mine.md"],"skills":{"paths":["/mine"],"urls":["https://x"]}}"#
        let object = try decode(AgentOrientation.openCodeConfigContent(existing: existing, root: URL(fileURLWithPath: "/fd/plugin")))
        XCTAssertEqual(object["model"] as? String, "ollama/qwen")
        XCTAssertEqual(object["instructions"] as? [String], ["mine.md", "/fd/plugin/context/session-start.md"])
        let skills = try XCTUnwrap(object["skills"] as? [String: Any])
        XCTAssertEqual(skills["paths"] as? [String], ["/mine", "/fd/plugin/skills", "/fd/plugin/agent-skills"])
        XCTAssertEqual(skills["urls"] as? [String], ["https://x"])
    }

    func testOpenCodeAddsNothingTwiceAndLeavesConfigItCannotReadAlone() throws {
        let once = AgentOrientation.openCodeConfigContent(existing: nil, root: URL(fileURLWithPath: "/fd/plugin"))
        XCTAssertEqual(AgentOrientation.openCodeConfigContent(existing: once, root: URL(fileURLWithPath: "/fd/plugin")), once)
        XCTAssertEqual(AgentOrientation.openCodeConfigContent(existing: "not json", root: URL(fileURLWithPath: "/fd/plugin")), "not json")
    }

    /// Beside Flight Deck's own folders, once, with the user's paths kept; and without a pack the
    /// value is the one a server with no guided project always got.
    func testOpenCodeConfigListsTheGuideSkills() throws {
        let plugin = URL(fileURLWithPath: "/fd/plugin"), pack = URL(fileURLWithPath: "/fd/guide")
        let existing = #"{"skills":{"paths":["/mine"]}}"#
        let once = AgentOrientation.openCodeConfigContent(existing: existing, root: plugin, guidePack: pack)
        let object = try decode(once)
        XCTAssertEqual((object["skills"] as? [String: Any])?["paths"] as? [String],
                       ["/mine", "/fd/plugin/skills", "/fd/plugin/agent-skills", "/fd/guide/skills"])
        XCTAssertEqual(object["instructions"] as? [String], ["/fd/plugin/context/session-start.md"],
                       "the server also serves projects that are not guided")
        XCTAssertEqual(AgentOrientation.openCodeConfigContent(existing: once, root: plugin, guidePack: pack), once)
        XCTAssertEqual(AgentOrientation.openCodeConfigContent(existing: existing, root: plugin, guidePack: nil),
                       AgentOrientation.openCodeConfigContent(existing: existing, root: plugin))
    }

    // MARK: - The launch install

    /// grok and gemini tabs never reach `prepare`, so this is the only thing that puts their
    /// files in place. A smoke test in the app found both homes empty when it lived in `prepare`.
    func testTheLaunchInstallPutsEachAgentsFilesWhereThatAgentLooks() async throws {
        let bundle = Bundle(for: Self.self)
        let grok = root.appendingPathComponent("grok", isDirectory: true)
        await AgentOrientation.installForLaunch(agent: .grok, home: grok, bundle: bundle, debugBuild: false,
                                                materialized: root.appendingPathComponent("no-plugin-copy"))
        XCTAssertTrue(AgentOrientation.homeSkills.contains(.peerMessaging), "the orientation names it")
        for skill in AgentOrientation.homeSkills {
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: grok.appendingPathComponent("skills/\(skill.directoryName)/SKILL.md").path), skill.directoryName)
        }

        let gemini = root.appendingPathComponent("gemini", isDirectory: true)
        await AgentOrientation.installForLaunch(agent: .gemini, home: gemini, bundle: bundle, debugBuild: false)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: gemini.appendingPathComponent("config/skills/flightdeck-orchestrate/SKILL.md").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: gemini.appendingPathComponent("config/skills/flightdeck-peer-messaging/SKILL.md").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: gemini.appendingPathComponent("config/plugins/flightdeck-orientation/hooks.json").path))

        let claude = root.appendingPathComponent("claude", isDirectory: true)
        await AgentOrientation.installForLaunch(agent: .claude, home: claude, bundle: bundle, debugBuild: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: claude.path), "claude takes its plugin at launch")

        let debug = root.appendingPathComponent("debug", isDirectory: true)
        await AgentOrientation.installForLaunch(agent: .grok, home: debug, bundle: bundle, debugBuild: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: debug.path), "a Debug build writes nothing")
    }

    /// Never part of the launch install, which every tab on the account runs.
    func testGuideSkillsInstallIntoGrokAndAgyHomes() async throws {
        let bundle = Bundle(for: Self.self)
        for (agent, skills) in [(AgentID.grok, "skills"), (.gemini, "config/skills")] {
            let home = root.appendingPathComponent(agent.rawValue, isDirectory: true)
            func installed(_ skill: CodexBundledSkill) -> Bool {
                FileManager.default.fileExists(
                    atPath: home.appendingPathComponent("\(skills)/\(skill.directoryName)/SKILL.md").path)
            }
            await AgentOrientation.installForLaunch(agent: agent, home: home, bundle: bundle, debugBuild: false)
            for skill in CodexBundledSkill.guideSet { XCTAssertFalse(installed(skill), skill.name) }

            await AgentOrientation.installGuideSkills(agent: agent, home: home, bundle: bundle, debugBuild: false)
            for skill in CodexBundledSkill.guideSet { XCTAssertTrue(installed(skill), "\(agent) \(skill.name)") }
        }
        let debug = root.appendingPathComponent("debug", isDirectory: true)
        await AgentOrientation.installGuideSkills(agent: .grok, home: debug, bundle: bundle, debugBuild: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: debug.path), "a Debug build writes nothing")
    }

    /// Whoever is guided is the one least able to work around a fault in Flight Deck, so a guided tab has
    /// the skill that drafts a report about it, beside the guide's own, on every agent.
    func testAGuidedTabHasTheBugReportSkillOnEveryAgent() async throws {
        let bundle = Bundle(for: Self.self), plugin = try plugin()
        let pack = try XCTUnwrap(GuidePluginLocation.directory(bundle: bundle))
        func has(_ names: [String], in folders: [URL], prefix: String = "", _ agent: AgentID) {
            for name in names {
                XCTAssertTrue(folders.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent("\(prefix)\(name)/SKILL.md").path) }, "\(agent) \(name)")
            }
        }
        let wanted = ["bug-report"] + CodexBundledSkill.guideSet.map(\.name)

        let ordinary = ClaudePluginLocation.injecting(into: FlagSet(values: [:]), pluginDirectory: plugin)
        guard case .claude(let flags) = GuideLaunch.claudeOptions(.claude(ordinary), guided: true, guidePack: pack),
              case .list(let plugins)? = flags.values["--plugin-dir"] else { return XCTFail("no plugins") }
        has(wanted, in: plugins.map { URL(fileURLWithPath: $0).appendingPathComponent("skills") }, .claude)

        let config = try decode(AgentOrientation.openCodeConfigContent(existing: nil, root: plugin, guidePack: pack))
        let paths = try XCTUnwrap((config["skills"] as? [String: Any])?["paths"] as? [String])
        has(wanted, in: paths.map { URL(fileURLWithPath: $0) }, .opencode)

        for (agent, skills) in [(AgentID.grok, "skills"), (.gemini, "config/skills")] {
            let home = root.appendingPathComponent("guided \(agent.rawValue)", isDirectory: true)
            await AgentOrientation.installForLaunch(agent: agent, home: home, bundle: bundle, debugBuild: false, materialized: plugin)
            await AgentOrientation.installGuideSkills(agent: agent, home: home, bundle: bundle, debugBuild: false)
            has(wanted, in: [home.appendingPathComponent(skills)], prefix: "flightdeck-", agent)
        }
        let codex = root.appendingPathComponent("guided codex", isDirectory: true)
        await CodexBundledSkill.installOffMainActor(
            skills: CodexBundledSkill.launchSet + CodexBundledSkill.guideSet, codexHome: codex, bundle: bundle, debugBuild: false)
        has(wanted, in: [codex.appendingPathComponent("skills")], prefix: "flightdeck-", .codex)
    }

    /// `SessionStore` remembers a copy only when it worked, so each way of not working has to say so.
    func testTheGuideInstallReportsWhetherItWorked() async throws {
        let bundle = Bundle(for: Self.self), file = root.appendingPathComponent("a file")
        try Data().write(to: file)
        for agent in [AgentID.grok, .gemini] {
            let good = root.appendingPathComponent("good \(agent.rawValue)")
            let worked = await AgentOrientation.installGuideSkills(agent: agent, home: good, bundle: bundle, debugBuild: false)
            XCTAssertTrue(worked, "\(agent)")
            let blocked = await AgentOrientation.installGuideSkills(
                agent: agent, home: file.appendingPathComponent("home"), bundle: bundle, debugBuild: false)
            XCTAssertFalse(blocked, "\(agent): nothing can be written under a file")
        }
        let late = await CodexBundledSkill.installOffMainActor(
            skills: [.guideStart], codexHome: root, bundle: bundle, timeoutSeconds: 0.05, debugBuild: false
        ) { _, _, _ in Thread.sleep(forTimeInterval: 0.5); return .installed }
        XCTAssertFalse(late, "timed out")
        let lateWork = await AgentOrientation.bounded(seconds: 0.05) { Thread.sleep(forTimeInterval: 0.5) }
        XCTAssertFalse(lateWork, "timed out")
    }

    /// A restored agy tab never reaches the launch install, and a plugin written before its project
    /// was guided has no guided text to print.
    func testAGuidedAgyStartAlsoBringsThePluginUpToDate() async throws {
        let home = root.appendingPathComponent("gemini", isDirectory: true)
        try AgyOrientation.installPlugin(text: "old", home: home)
        await AgentOrientation.installGuideSkills(agent: .gemini, home: home, bundle: Bundle(for: Self.self), debugBuild: false)
        let printed = try startScript(in: home, ["FLIGHT_DECK_SESSION_ID": "ABC", "FD_GUIDED": "1"])
        XCTAssertTrue(try message(printed).contains("This project is guided."), printed)
        // Deleted from the home, the skills stay deleted, so the text says where to read them.
        for skill in CodexBundledSkill.guideSet {
            XCTAssertTrue(try message(printed).contains("/skills/\(skill.name)/SKILL.md`"), printed)
        }
        let worker = try startScript(in: home, ["FLIGHT_DECK_SESSION_ID": "ABC", "FD_GUIDED": "1", "FD_GUIDE_ROLE": "worker"])
        assertIsForAWorker(try message(worker))
    }

    // MARK: - agy

    private func startScript(in home: URL, _ environment: [String: String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "./session-start.sh"]
        process.currentDirectoryURL = home.appendingPathComponent("config/plugins/flightdeck-orientation", isDirectory: true)
        process.environment = environment.merging(["PATH": "/usr/bin:/bin"]) { $1 }
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: data, as: UTF8.self)
    }

    /// The one system message `printed` injects. Parsing it as one object is also the check that the
    /// script printed one JSON document and not two.
    private func message(_ printed: String) throws -> String {
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(printed.utf8)) as? [String: Any])
        let steps = try XCTUnwrap(object["injectSteps"] as? [[String: Any]])
        XCTAssertEqual(steps.count, 1)
        return try XCTUnwrap((steps.first?["systemMessage"] as? [String: Any])?["systemMessage"] as? String)
    }

    func testAgyStartScriptPrintsGuidedTextOnlyUnderFDGuided() throws {
        let home = root.appendingPathComponent("gemini", isDirectory: true)
        try AgyOrientation.installPlugin(text: "normal", guide: "guided \"text\"", home: home)
        let tab = ["FLIGHT_DECK_SESSION_ID": "ABC"]
        XCTAssertEqual(try message(startScript(in: home, tab)), "normal")
        XCTAssertEqual(try message(startScript(in: home, tab.merging(["FD_GUIDED": "1"]) { $1 })),
                       "normal\n\nguided \"text\"")
        XCTAssertEqual(try message(startScript(in: home, tab.merging(["FD_GUIDED": "true"]) { $1 })), "normal",
                       "the same exact value fd-guide accepts")
        XCTAssertEqual(try startScript(in: home, ["FD_GUIDED": "1"]), "", "still silent outside a Flight Deck tab")

        let markers = GuideOffMarker(folder: root.appendingPathComponent("guide off"))
        let guided = tab.merging(["FD_GUIDED": "1", "FD_GUIDE_OFF": markers.file(for: "/p").path]) { $1 }
        XCTAssertEqual(try message(startScript(in: home, guided)), "normal\n\nguided \"text\"")
        try markers.write(for: "/p")
        XCTAssertEqual(try message(startScript(in: home, guided)), "normal", "switched off since the tab was launched")

        // A bundle without the pack: a guided tab still hears the normal orientation.
        try AgyOrientation.installPlugin(text: "normal", home: home)
        XCTAssertEqual(try message(startScript(in: home, tab.merging(["FD_GUIDED": "1"]) { $1 })), "normal")
    }

    /// The guided text and the pre-edit hook are in one plugin, and neither costs a tab the other.
    func testAGuidedAgyPluginKeepsThePreEditHook() throws {
        let home = root.appendingPathComponent("gemini", isDirectory: true)
        let script = Data("#!/bin/bash -p\n".utf8)
        try AgyOrientation.installPlugin(text: "normal", guide: "guided", home: home, editScript: script)
        let folder = home.appendingPathComponent("config/plugins/flightdeck-orientation", isDirectory: true)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(AgyOrientation.editScriptName)), script)
        let hooks = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("hooks.json"))) as? [String: Any]
        XCTAssertEqual(Set(try XCTUnwrap(hooks?["flightdeck"] as? [String: Any]).keys), ["SessionStart", "PreToolUse"])
        XCTAssertEqual(try message(startScript(in: home, ["FLIGHT_DECK_SESSION_ID": "ABC", "FD_GUIDED": "1"])), "normal\n\nguided")
    }

    func testTheAgyPluginInjectsTheTextOnlyInsideAFlightDeckTab() throws {
        let home = root.appendingPathComponent("gemini", isDirectory: true)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "line \"one\"\nline two", home: home), .installed)
        let folder = home.appendingPathComponent("config/plugins/flightdeck-orientation", isDirectory: true)

        let hooks = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("hooks.json"))) as? [String: Any])
        let start = try XCTUnwrap((hooks["flightdeck"] as? [String: Any])?["SessionStart"] as? [[String: Any]])
        XCTAssertEqual(start.first?["command"] as? String, "./session-start.sh")

        func run(_ environment: [String: String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "./session-start.sh"]
            process.currentDirectoryURL = folder
            process.environment = environment.merging(["PATH": "/usr/bin:/bin"]) { $1 }
            let out = Pipe()
            process.standardOutput = out
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return String(decoding: data, as: UTF8.self)
        }

        XCTAssertEqual(try run([:]), "", "an agy outside Flight Deck hears nothing")
        let printed = try run(["FLIGHT_DECK_SESSION_ID": "ABC"])
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(printed.utf8)) as? [String: Any])
        let step = try XCTUnwrap((object["injectSteps"] as? [[String: Any]])?.first)
        XCTAssertEqual((step["systemMessage"] as? [String: Any])?["systemMessage"] as? String, "line \"one\"\nline two")
    }

    /// A refresh swaps the folder in under agy tabs that are starting. A script made executable only
    /// after the swap leaves a moment in which such a tab cannot run it and hears nothing.
    func testTheAgyScriptIsExecutableBeforeTheRefreshedPluginIsSwappedIn() throws {
        let home = root.appendingPathComponent("gemini", isDirectory: true)
        let config = AgyOrientation.configRoot(home: home)
        try AgyOrientation.installPlugin(text: "v1", home: home)
        let entries = try AgyOrientation.pluginEntries(text: "v2")
        var staged: [Bool] = []
        let outcome = try AgyOrientation.plugin.install(entries: entries, codexHome: config) { written in
            guard written == entries.count else { return }
            let plugins = config.appendingPathComponent("plugins")
            for name in try FileManager.default.contentsOfDirectory(atPath: plugins.path) where name.contains(".staging-") {
                staged.append(FileManager.default.isExecutableFile(
                    atPath: plugins.appendingPathComponent("\(name)/\(AgyOrientation.scriptName)").path))
            }
        }
        XCTAssertEqual(outcome, .refreshed)
        XCTAssertEqual(staged, [true])
        XCTAssertTrue(FileManager.default.isExecutableFile(
            atPath: config.appendingPathComponent("plugins/flightdeck-orientation/\(AgyOrientation.scriptName)").path))
    }

    func testTheAgyPluginFollowsTheManagedFolderContract() throws {
        let home = root.appendingPathComponent("gemini", isDirectory: true)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "v1", home: home), .installed)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "v1", home: home), .current)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "v2", home: home), .refreshed)

        let manifest = home.appendingPathComponent("config/plugins/flightdeck-orientation/plugin.json")
        try Data(#"{"name":"mine"}"#.utf8).write(to: manifest)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "v3", home: home), .userEdited)
        XCTAssertEqual(try String(contentsOf: manifest, encoding: .utf8), #"{"name":"mine"}"#)

        try FileManager.default.removeItem(at: manifest)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "v3", home: home), .userDeleted)
    }
}
