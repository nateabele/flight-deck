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
}
