import FleetKit
import XCTest
@testable import FlightDeck

final class CodexScreenPromptTests: XCTestCase {
    func testHeredocApprovalIncludesReasonEnvironmentAndWholeCommand() throws {
        let screen = """
        Would you like to run the following command?
        Environment: local
        Reason: May I identify only the Execute agent?

        $ python3 - <<'PY'
        print('processes')
        PY

        › 1. Yes, proceed (y)
          2. No (esc)

        Press enter to confirm or esc to cancel
        """
        guard case .question(_, let questions) = try XCTUnwrap(CodexScreenPrompt.read(screen)) else { return XCTFail() }
        XCTAssertTrue(questions[0].question.contains("May I identify only"))
        XCTAssertTrue(questions[0].question.contains("Environment: local"))
        XCTAssertTrue(questions[0].question.contains("print('processes')"))
        XCTAssertNotEqual(CodexScreenPrompt.read(screen)?.callID,
                          CodexScreenPrompt.read(screen.replacingOccurrences(of: "print('processes')", with: "print('other command')"))?.callID)
    }
    private func capture(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Fixtures/Codex/\(name).captured.txt"), encoding: .utf8)
    }

    func testCapturedTrustAndApprovalMenusBecomePhoneOffers() throws {
        for name in ["workspace-trust", "approval-command", "approval-command-row1"] {
            guard case .question(let call, let questions) = try XCTUnwrap(CodexScreenPrompt.read(capture(name))) else { return XCTFail("missing menu") }
            XCTAssertTrue(ScreenPromptID.isMenu(call))
            XCTAssertGreaterThan(questions[0].options.count, 1)
            XCTAssertFalse(questions[0].allowsOther)
        }
        XCTAssertEqual(try CodexScreenPrompt.read(capture("approval-command"))?.callID,
                       try CodexScreenPrompt.read(capture("approval-command-row1"))?.callID,
                       "moving focus does not change the identity of the menu")
    }

    /// The startup hook review codex 0.172 draws when a hook is new or changed. Its footer is
    /// `enter confirm · esc skip`, not `Press enter …`; on 2026-11-25 a codex tab sat on it for
    /// an hour reading `idle`, the phone had no card to answer, and a prompt sent to the tab
    /// waited behind it until the phone reported it `neverDelivered`.
    func testCapturedHooksReviewBecomesAPhoneOffer() throws {
        let screen = try capture("hooks-review")
        guard case .question(let call, let questions) = try XCTUnwrap(CodexScreenPrompt.read(screen)) else { return XCTFail() }
        XCTAssertTrue(ScreenPromptID.isMenu(call))
        XCTAssertEqual(questions[0].header, "Hooks need review")
        XCTAssertTrue(questions[0].question.contains("1 hook is new or changed."))
        XCTAssertTrue(questions[0].question.contains("outside the sandbox"))
        XCTAssertEqual(questions[0].options.map(\.label),
                       ["Review hooks", "Trust all and continue", "Continue without trusting (hooks won't run)"])
        XCTAssertFalse(questions[0].allowsOther)
        XCTAssertEqual(call, try CodexScreenPrompt.read(capture("hooks-review-row1"))?.callID,
                       "moving focus does not change the identity of the menu")
    }

    func testNumberedOutputWithoutADialogFooterIsNotAnOffer() {
        XCTAssertNil(CodexScreenPrompt.read("› 1. First\n  2. Second"))
    }
}
