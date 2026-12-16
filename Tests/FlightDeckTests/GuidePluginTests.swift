import GuideKit
import XCTest
@testable import FlightDeck

final class GuidePluginTests: XCTestCase {
    private var bundle: Bundle { Bundle(for: Self.self) }

    func testTheBundleCarriesTheGuidePack() throws {
        let dir = try XCTUnwrap(GuidePluginLocation.directory(bundle: bundle))
        let wrapper = dir.appendingPathComponent("bin/fd-guide-hook").path
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: wrapper))
    }

    // Why: claude resolves `name:` against the folder; a mismatch silently loses the skill.
    func testSkillFrontmatterNamesItsFolder() throws {
        let skills = try XCTUnwrap(GuidePluginLocation.directory(bundle: bundle)).appendingPathComponent("skills")
        let folders = try FileManager.default.contentsOfDirectory(atPath: skills.path)
        XCTAssertEqual(Set(folders), ["guide-start", "guide-explain"])
        for folder in folders {
            let text = try String(contentsOf: skills.appendingPathComponent("\(folder)/SKILL.md"), encoding: .utf8)
            XCTAssertTrue(text.hasPrefix("---\nname: \(folder)\ndescription: "), folder)
        }
    }

    /// An agent follows these word for word, so a long one is one it loses its place in.
    func testEachSkillIsShort() throws {
        let pack = try XCTUnwrap(GuidePluginLocation.directory(bundle: bundle))
        for skill in CodexBundledSkill.guideSet {
            let text = try String(contentsOf: GuidePluginLocation.skillFile(skill.name, in: pack), encoding: .utf8)
            XCTAssertLessThan(text.components(separatedBy: "\n").count, 80, skill.name)
        }
    }

    /// Both texts that send an agent to `guide-start` name every state it is for. An amendment left
    /// out would stay unconfirmed, and the gate open, for good.
    func testEveryUnconfirmedStateLeadsToGuideStart() throws {
        let pack = try XCTUnwrap(GuidePluginLocation.directory(bundle: bundle))
        let orientation = try String(contentsOf: pack.appendingPathComponent("context/guided-start.md"), encoding: .utf8)
        let skill = try String(contentsOf: GuidePluginLocation.skillFile("guide-start", in: pack), encoding: .utf8)
        let description = try XCTUnwrap(skill.components(separatedBy: "\n").first { $0.hasPrefix("description: ") })
        for text in [orientation, description] {
            for state in ["absent", "draft", "stale"] { XCTAssertTrue(text.contains("`\(state)`"), "\(state): \(text)") }
        }
    }

    /// "Never ask the person anything an agent can do" reads as "never bring up a report", so the text says
    /// that a report is not such a question, and who does the asking.
    func testTheOrientationLeavesRoomForABugReport() throws {
        let pack = try XCTUnwrap(GuidePluginLocation.directory(bundle: bundle))
        let text = try String(contentsOf: pack.appendingPathComponent("context/guided-start.md"), encoding: .utf8)
        XCTAssertTrue(text.contains("`bug-report` skill"), text)
        XCTAssertTrue(text.contains("Flight Deck asks the person whether to send it"), text)
        XCTAssertFalse(text.components(separatedBy: "\n").contains { $0.contains("bug-report") && $0.contains("?") })
    }

    /// `fd-guide brief status` reports the home folder as no project. Without its own step for that the
    /// skill wrote the brief there, and the next product's went over it.
    func testGuideStartGivesEachProductItsOwnFolder() throws {
        let pack = try XCTUnwrap(GuidePluginLocation.directory(bundle: bundle))
        let skill = try String(contentsOf: GuidePluginLocation.skillFile("guide-start", in: pack), encoding: .utf8)
        let section = "## Give a product its own folder"
        XCTAssertTrue(skill.contains("If `project` is `null`, this tab is in the home folder. Never write a brief there."))
        XCTAssertEqual(skill.components(separatedBy: "\"Give a product its own folder\"").count, 3, "from the home folder, and for a second product")
        let steps = try XCTUnwrap(skill.components(separatedBy: section).dropFirst().first?.components(separatedBy: "\n## ").first)
        // The verb as the CLI parses it, and the menu item as the app names it.
        let move = try XCTUnwrap(steps.components(separatedBy: "`").first { $0.hasPrefix("flightdeck move") })
        XCTAssertNoThrow(try CLIArguments.parse(Array(move.split(separator: " ").map(String.init).dropFirst())))
        XCTAssertTrue(steps.contains("File > Add Project…"))
    }

    // Why: CodexBundledSkillTests compares the ClaudePlugin skill folders with the launch set.
    func testTheGuidePackIsNotInTheClaudePlugin() throws {
        let claude = try XCTUnwrap(ClaudePluginLocation.directory(bundle: bundle)).appendingPathComponent("skills")
        let folders = try FileManager.default.contentsOfDirectory(atPath: claude.path)
        XCTAssertFalse(folders.contains { $0.hasPrefix("guide-") })
    }
}

// Why: a hook must never fail closed on its own error, and outside a guided tab it must say nothing.
extension GuidePluginTests {
    private func runWrapper(_ args: [String], env: [String: String]) throws -> (status: Int32, out: String) {
        let dir = try XCTUnwrap(GuidePluginLocation.directory(bundle: Bundle(for: Self.self)))
        let p = Process()
        p.executableURL = dir.appendingPathComponent("bin/fd-guide-hook")
        p.arguments = args
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func testAMissingBinaryAllowsWithNoOutput() throws {
        let r = try runWrapper(["stop-gate", "claude"],
                               env: ["FD_GUIDED": "1", "FLIGHTDECK_GUIDE_BIN": "/nonexistent", "PATH": "/usr/bin:/bin"])
        XCTAssertEqual(r.status, 0)
        XCTAssertEqual(r.out, "")
    }

    /// grok's hooks file loads in every tab on the account, so the script is what keeps a developer's
    /// tab untouched: it must stop before it starts `fd-guide`.
    func testOutsideAGuidedTabTheBinaryIsNotEvenStarted() throws {
        for (environment, expected) in [([:], ""), (["FD_GUIDED": "1"], "hook stop-gate --agent grok\n")] as [([String: String], String)] {
            let r = try runWrapper(["stop-gate", "grok"], env: environment.merging(
                ["FLIGHTDECK_GUIDE_BIN": "/bin/echo", "PATH": "/usr/bin:/bin"]) { $1 })
            XCTAssertEqual(r.status, 0)
            XCTAssertEqual(r.out, expected)
        }
    }

    /// The hook's output is JSON the agent parses. A line printed by the person's own `.zshenv` in
    /// front of it would make the agent drop the decision, and with it the gate.
    func testAPersonsShellStartupFileCannotPrintIntoTheHook() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("zshenv \(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("echo noise\n".utf8).write(to: home.appendingPathComponent(".zshenv"))
        let r = try runWrapper(["stop-gate", "claude"], env: [
            "FD_GUIDED": "1", "FLIGHTDECK_GUIDE_BIN": "/bin/echo", "PATH": "/usr/bin:/bin", "HOME": home.path])
        XCTAssertEqual(r.out, "hook stop-gate --agent claude\n")
    }

    /// claude's half of "a worker is never told to interview anyone"; the other agents' are in
    /// `GuideCodexTests`, `GuideAgentDeliveryTests` and `AgentOrientationTests`.
    func testAClaudeWorkerGetsTheWorkersOrientation() throws {
        let r = try runWrapper(["orientation", "claude"],
                               env: ["FD_GUIDED": "1", "FD_GUIDE_ROLE": "worker", "PATH": "/usr/bin:/bin"])
        assertIsForAWorker(r.out)
    }

    func testOrientationPrintsOnlyInAGuidedTab() throws {
        let dir = try XCTUnwrap(GuidePluginLocation.directory(bundle: Bundle(for: Self.self)))
        let text = try String(contentsOf: dir.appendingPathComponent("context/guided-start.md"), encoding: .utf8)
        let guided = try runWrapper(["orientation", "claude"], env: ["FD_GUIDED": "1", "PATH": "/usr/bin:/bin"])
        XCTAssertEqual(guided.status, 0)
        XCTAssertEqual(guided.out, text)
        let plain = try runWrapper(["orientation", "claude"], env: ["PATH": "/usr/bin:/bin"])
        XCTAssertEqual(plain.status, 0)
        XCTAssertEqual(plain.out, "")
    }

    /// A first message of "Test" was answered with "the session is working" and a folder path: the text
    /// said what to do about a missing brief and never when to look. Real claude turns on the new text
    /// opened with a question about the product.
    func testTheFirstReplyOpensTheConversationWhateverThePersonTyped() throws {
        let pack = try XCTUnwrap(GuidePluginLocation.directory(bundle: Bundle(for: Self.self)))
        let start = try String(contentsOf: pack.appendingPathComponent("context/guided-start.md"), encoding: .utf8)
        for part in ["Before your first reply", "whatever the person's first message says", "leave out folder paths"] {
            XCTAssertTrue(start.contains(part), part)
        }
        let skill = try String(contentsOf: pack.appendingPathComponent("skills/guide-start/SKILL.md"), encoding: .utf8)
        XCTAssertTrue(skill.contains("What would you like to make?"))
    }

    /// claude reads the orientation again at every `/clear` and compaction. In a tab whose project was
    /// switched off since, it would be told once more never to ask the person anything.
    func testOrientationIsSilentOnceTheProjectIsSwitchedOff() throws {
        let markers = GuideOffMarker(folder: FileManager.default.temporaryDirectory.appendingPathComponent("guide off \(UUID())"))
        defer { try? FileManager.default.removeItem(at: markers.folder) }
        let env = ["FD_GUIDED": "1", "FD_GUIDE_OFF": markers.file(for: "/p").path, "PATH": "/usr/bin:/bin"]
        XCTAssertNotEqual(try runWrapper(["orientation", "claude"], env: env).out, "")
        try markers.write(for: "/p")
        let off = try runWrapper(["orientation", "claude"], env: env)
        XCTAssertEqual(off.status, 0)
        XCTAssertEqual(off.out, "")
    }
}

/// The orientation a swarm worker is given: decide, log, and `BLOCKED:`. A worker sent to
/// `guide-start` would put its questions to a chat nobody reads.
func assertIsForAWorker(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(text.contains("`BLOCKED:`"), text, file: file, line: line)
    XCTAssertTrue(text.contains("`fd-guide decide"), text, file: file, line: line)
    XCTAssertTrue(text.contains("Never run the `guide-start` skill"), text, file: file, line: line)
    XCTAssertFalse(text.contains("`absent`"), text, file: file, line: line)
    XCTAssertFalse(text.contains("SKILL.md"), text, file: file, line: line)
}
