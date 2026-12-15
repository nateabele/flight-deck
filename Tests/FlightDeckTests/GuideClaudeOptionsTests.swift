import XCTest
@testable import FlightDeck

final class GuideClaudeOptionsTests: XCTestCase {
    private let bundled = URL(fileURLWithPath: "/tmp/claude-plugin")
    private let guide = URL(fileURLWithPath: "/tmp/guide-plugin")

    private func claude(_ values: [String: FlagValue] = [:]) -> AgentOptions {
        .claude(FlagSet(values: values))
    }

    private func flags(_ options: AgentOptions) -> FlagSet {
        guard case .claude(let flags) = options else { XCTFail("not claude options"); return FlagSet() }
        return flags
    }

    func testAGuidedClaudeTabGetsThePackAndAutoMode() {
        let input = claude(["--plugin-dir": .list([bundled.path])])
        let out = flags(GuideLaunch.claudeOptions(input, guided: true, guidePack: guide))
        XCTAssertEqual(out.values["--plugin-dir"], .list([bundled.path, guide.path]))
        XCTAssertEqual(out.values["--permission-mode"], .value("auto"))
    }

    /// The command line, not the option list: written after one `--plugin-dir`, the pack's path became
    /// the person's first message and no guide skill or hook loaded.
    func testThePackReachesClaudeBehindItsOwnFlag() {
        let input = claude(["--plugin-dir": .list([bundled.path])])
        let line = ClaudeFlagSerializer.serialize(flags(GuideLaunch.claudeOptions(input, guided: true, guidePack: guide)))
        XCTAssertTrue(line.contains("--plugin-dir \(bundled.path) --plugin-dir \(guide.path)"), line)
    }

    func testAnExplicitPermissionChoiceIsKept() {
        let chosen = claude(["--permission-mode": .value("acceptEdits")])
        XCTAssertEqual(flags(GuideLaunch.claudeOptions(chosen, guided: true, guidePack: guide)).values["--permission-mode"],
                       .value("acceptEdits"))
        for flag in ["--dangerously-skip-permissions", "--allow-dangerously-skip-permissions"] {
            let out = flags(GuideLaunch.claudeOptions(claude([flag: .on]), guided: true, guidePack: guide))
            XCTAssertNil(out.values["--permission-mode"], flag)
            XCTAssertEqual(out.values[flag], .on)
        }
    }

    func testApplyingTwiceAddsThePackOnce() {
        let once = GuideLaunch.claudeOptions(claude(), guided: true, guidePack: guide)
        XCTAssertEqual(GuideLaunch.claudeOptions(once, guided: true, guidePack: guide), once)
        XCTAssertEqual(flags(once).values["--plugin-dir"], .list([guide.path]))
    }

    func testANotGuidedTabIsUnchanged() {
        let input = claude(["--plugin-dir": .list([bundled.path])])
        XCTAssertEqual(GuideLaunch.claudeOptions(input, guided: false, guidePack: guide), input)
        let codex = AgentOptions.empty(for: .codex)
        XCTAssertEqual(GuideLaunch.claudeOptions(codex, guided: true, guidePack: guide), codex)
    }

    func testAMissingPackStillSetsAutoMode() {
        let out = flags(GuideLaunch.claudeOptions(claude(), guided: true, guidePack: nil))
        XCTAssertNil(out.values["--plugin-dir"])
        XCTAssertEqual(out.values["--permission-mode"], .value("auto"))
    }
}
