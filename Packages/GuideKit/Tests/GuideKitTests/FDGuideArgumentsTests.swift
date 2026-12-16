import XCTest
@testable import GuideKit

final class FDGuideArgumentsTests: XCTestCase {
    func testParsesEveryVerb() throws {
        XCTAssertEqual(try FDGuideArguments.parse(["brief", "status"]).command, .briefStatus)
        XCTAssertEqual(try FDGuideArguments.parse(["brief", "show"]).command, .briefShow)
        XCTAssertEqual(try FDGuideArguments.parse(["brief", "request-confirm"]).command, .briefRequestConfirm)
        // The app writes that one itself, once the person has answered its card.
        XCTAssertThrowsError(try FDGuideArguments.parse(["brief", "confirm", "--via", "card"]))
        XCTAssertFalse(FDGuideArguments.usage.contains("card"))
        XCTAssertEqual(try FDGuideArguments.parse(["brief", "confirm", "--via", "plan-approval"]).command,
                       .briefConfirm(via: "plan-approval"))
        XCTAssertEqual(try FDGuideArguments.parse(["decide", "--what", "A", "--why", "B", "--undo", "C"]).command,
                       .decide(what: "A", why: "B", instead: nil, undo: "C"))
        XCTAssertEqual(try FDGuideArguments.parse(["decide", "--what", "A", "--why", "B", "--undo", "C", "--instead", "D"]).command,
                       .decide(what: "A", why: "B", instead: "D", undo: "C"))
        XCTAssertEqual(try FDGuideArguments.parse(["hook", "stop-gate", "--agent", "claude"]).command, .hook(.stopGate, agent: .claude))
        XCTAssertEqual(try FDGuideArguments.parse(["hook", "ask-gate", "--agent", "codex"]).command, .hook(.askGate, agent: .codex))
        XCTAssertEqual(try FDGuideArguments.parse(["gate", "judge", "--raised-need"]).command, .gateJudge(raisedNeed: true))
        XCTAssertEqual(try FDGuideArguments.parse(["gate", "judge"]).command, .gateJudge(raisedNeed: false))
        XCTAssertEqual(try FDGuideArguments.parse(["--project", "/p", "brief", "show"]).project?.path, "/p")
        XCTAssertEqual(try FDGuideArguments.parse(["brief", "show", "--project", "/p"]).project?.path, "/p")
        XCTAssertNil(try FDGuideArguments.parse(["brief", "show"]).project)
        XCTAssertEqual(try FDGuideArguments.parse(["--help"]).command, .help)
        XCTAssertEqual(try FDGuideArguments.parse(["decide", "--what", "A", "--why", "B", "--undo", "C", "--instead", ""]).command,
                       .decide(what: "A", why: "B", instead: nil, undo: "C"))
    }

    func testUsageErrors() {
        XCTAssertThrowsError(try FDGuideArguments.parse(["brief", "confirm", "--via", "email"]))
        XCTAssertThrowsError(try FDGuideArguments.parse(["brief", "confirm"]))
        XCTAssertThrowsError(try FDGuideArguments.parse(["decide", "--what", "A"]))          // why and undo are required
        XCTAssertThrowsError(try FDGuideArguments.parse(["hook", "ask-gate", "--agent", "cursor"]))
        XCTAssertThrowsError(try FDGuideArguments.parse(["hook", "ask-gate"]))
        XCTAssertThrowsError(try FDGuideArguments.parse(["hook", "nope", "--agent", "claude"]))
        XCTAssertThrowsError(try FDGuideArguments.parse(["frobnicate"]))
        XCTAssertThrowsError(try FDGuideArguments.parse(["brief", "status", "--bogus"]))
        XCTAssertThrowsError(try FDGuideArguments.parse(["brief", "show", "--project"]))
    }

    func testTheStageCommands() throws {
        func change(_ argv: String...) throws -> FDGuideCommand { try FDGuideArguments.parse(argv).command }
        XCTAssertEqual(try change("keys", #"[{"label":"My regulars","says":"My regulars. They already know us.","note":"They know the bakery"}]"#),
                       .stage(.keys([GuideKey(label: "My regulars", says: "My regulars. They already know us.", note: "They know the bakery")])))
        XCTAssertEqual(try change("keys", #"[{"label":" a ","says":"b"}]"#), .stage(.keys([GuideKey(label: "a", says: "b")])))
        XCTAssertEqual(try change("keys", "--clear"), .stage(.keys([])))
        XCTAssertEqual(try change("show", "http://localhost:3000"), .stage(.show(URL(string: "http://localhost:3000")!)))
        XCTAssertEqual(try change("building", "Adding your prices"), .stage(.building("Adding your prices")))
        XCTAssertEqual(try change("building", "--clear"), .stage(.building(nil)))
    }

    /// Refused here too, with the app not running. The sentence is all the agent is told, so it is no usage text.
    func testARefusedStageCommandSaysWhyInOneSentence() {
        for argv in [["keys"], ["keys", "[]"], ["keys", "nonsense"], ["keys", #"[{"label":"a"}]"#], ["keys", #"[{"label":"a","says":"/clear"}]"#],
                     ["keys", "[]", "--clear"], ["show"], ["show", "https://example.com"], ["show", ""], ["show", "http://localhost:1", "x"],
                     ["building"], ["building", "x", "--clear"], ["keys", "--via", "x"]] {
            XCTAssertThrowsError(try FDGuideArguments.parse(argv), "\(argv)") { error in
                guard let refusal = error as? StageRefusal else { return XCTFail("\(argv): \(error)") }
                XCTAssertTrue(refusal.message.hasSuffix(".") && !refusal.message.contains("\n"), refusal.message)
            }
        }
        XCTAssertThrowsError(try FDGuideArguments.parse(["brief", "status", "--clear"])) { XCTAssertTrue($0 is FDGuideUsageError) }
    }

    func testNoArgumentsIsAUsageError() {
        XCTAssertThrowsError(try FDGuideArguments.parse([]))
    }

    /// A hook line that exits 2 blocks the agent, so main must be able to tell hook errors apart.
    func testMalformedHookLinesAreMarkedSoMainFailsOpen() {
        for argv in [["--project", "/p", "hook", "ask-gate", "--agent", "bogus"],
                     ["hook", "nonsense", "--agent", "claude"],
                     ["hook", "ask-gate"],
                     ["hook", "ask-gate", "--agent"]] {
            XCTAssertThrowsError(try FDGuideArguments.parse(argv)) { error in
                XCTAssertEqual((error as? FDGuideUsageError)?.isHook, true, "\(argv)")
            }
        }
        XCTAssertThrowsError(try FDGuideArguments.parse(["brief", "confirm", "--via", "email"])) { error in
            XCTAssertEqual((error as? FDGuideUsageError)?.isHook, false)
        }
    }
}
