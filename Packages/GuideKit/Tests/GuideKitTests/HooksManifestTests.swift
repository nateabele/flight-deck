import XCTest
@testable import GuideKit

final class HooksManifestTests: XCTestCase {
    private static let wrapper = "\"${CLAUDE_PLUGIN_ROOT}/bin/fd-guide-hook\""

    /// The pack is a folder, not a package resource, so the test walks up from this file to find it.
    private var packRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Resources/GuidePlugin").standardized
    }

    // Why: hooks/hooks.json is generated from the manifest by hand. An edit to one without the
    // other would leave claude running different gates than every other agent.
    func testTheShippedClaudeHooksAreTheManifestTranslated() throws {
        let manifest = try HooksManifest.load(Data(contentsOf: packRoot.appendingPathComponent("hooks.manifest.json")))
        let shipped = try JSONSerialization.jsonObject(
            with: Data(contentsOf: packRoot.appendingPathComponent("hooks/hooks.json"))) as! NSDictionary
        XCTAssertEqual(shipped, HooksManifest.claudeHooks(manifest, wrapper: Self.wrapper) as NSDictionary)
    }

    func testTheQuestionMatchBecomesClaudesQuestionTool() throws {
        let bindings = [HookBinding(event: .preToolUse, match: "question", run: "ask-gate")]
        let hooks = HooksManifest.claudeHooks(bindings, wrapper: "W")
        let pre = (hooks["hooks"] as! [String: Any])["PreToolUse"] as! [[String: Any]]
        XCTAssertEqual(pre.first?["matcher"] as? String, "AskUserQuestion")
        let command = ((pre.first?["hooks"] as! [[String: Any]]).first)?["command"] as? String
        XCTAssertEqual(command, "W ask-gate claude")
    }

    func testThePlanModeMatchBecomesTheToolThatAsksToEnterIt() throws {
        let hooks = HooksManifest.claudeHooks([HookBinding(event: .preToolUse, match: "planMode", run: "ask-gate")], wrapper: "W")
        let pre = (hooks["hooks"] as! [String: Any])["PreToolUse"] as! [[String: Any]]
        XCTAssertEqual(pre.first?["matcher"] as? String, "EnterPlanMode")
    }

    /// The binary refuses plan mode only if claude starts it for that tool.
    func testTheShippedManifestGatesQuestionsAndPlanMode() throws {
        let manifest = try HooksManifest.load(Data(contentsOf: packRoot.appendingPathComponent("hooks.manifest.json")))
        XCTAssertEqual(manifest.filter { $0.run == "ask-gate" }.map(\.match), ["question", "planMode"])
    }

    func testAnUnknownEventFailsToLoad() {
        let data = Data(#"[{"event":"nope","run":"x"}]"#.utf8)
        XCTAssertThrowsError(try HooksManifest.load(data))
    }
}
