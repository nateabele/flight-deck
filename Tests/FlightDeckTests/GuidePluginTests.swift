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
