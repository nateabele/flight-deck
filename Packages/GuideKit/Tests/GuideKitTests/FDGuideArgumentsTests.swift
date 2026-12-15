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
