import FleetKit
import XCTest
@testable import FlightDeck

final class PeerCLIArgumentsTests: XCTestCase {
    func testSendPreservesLiteralDashLedBody() throws {
        let request = try XCTUnwrap(PeerCLI.parse(["send", "target", "--notify-when-idle", "--", "--body"]))
        XCTAssertEqual(request.target, "target")
        XCTAssertEqual(request.message, "--body")
        XCTAssertTrue(request.notifyWhenIdle)
        XCTAssertNil(request.timeout)
    }
    func testReceiveCursorAndOperatorSource() throws {
        let id = UUID()
        let request = try XCTUnwrap(PeerCLI.parse(["receive", "--after", "12", "--from", id.uuidString]))
        XCTAssertEqual(request.after, 12)
        XCTAssertEqual(request.source, id)
    }
    func testAskTakesATitleAndDefaultsToATimeoutInsideABashToolLimit() throws {
        let request = try XCTUnwrap(PeerCLI.parse(["ask", "Standard Library", "Which sections?"]))
        XCTAssertEqual(request.operation, "ask")
        XCTAssertEqual(request.target, "Standard Library")
        XCTAssertEqual(request.message, "Which sections?")
        XCTAssertEqual(request.timeout, 110)
        XCTAssertLessThan(PeerCLI.defaultAskTimeout + 5, 120)
        XCTAssertEqual(try PeerCLI.parse(["ask", "t", "q", "--timeout", "540"])?.timeout, 540)
    }
    func testHelpAfterAVerbPrintsUsageInsteadOfFailing() throws {
        XCTAssertNil(try PeerCLI.parse(["send", "--help"]))
        XCTAssertNil(try PeerCLI.parse(["ask", "-h"]))
        XCTAssertNil(try PeerCLI.parse(["--help"]))
        // After `--` it is message text.
        XCTAssertEqual(try PeerCLI.parse(["send", "t", "--", "--help"])?.message, "--help")
    }
    func testApprovalAndPermissionChangesAreNotAgentCLICommands() {
        XCTAssertThrowsError(try PeerCLI.parse(["approve", "id"]))
        XCTAssertThrowsError(try PeerCLI.parse(["inbound", "accept"]))
        XCTAssertThrowsError(try PeerCLI.parse(["receive", "--after", "-1"]))
        XCTAssertThrowsError(try PeerCLI.parse(["send", "target"]))
        XCTAssertThrowsError(try PeerCLI.parse(["list", "--notify-when-idle"]))
        XCTAssertThrowsError(try PeerCLI.parse(["ask", "target"]))
        XCTAssertThrowsError(try PeerCLI.parse(["ask", "t", "q", "--notify-when-idle"]))
        XCTAssertThrowsError(try PeerCLI.parse(["send", "t", "q", "--timeout", "5"]))
        XCTAssertThrowsError(try PeerCLI.parse(["ask", "t", "q", "--timeout", "0"]))
        XCTAssertThrowsError(try PeerCLI.parse(["ask", "t", "q", "--timeout", "3601"]))
    }
    func testEnvelopeBodyIsTheTextInside() {
        let content = "<cross-session-message from=\"uds:/tmp/x.sock\" from-name=\"A\" from-mode=\"prompting\">\nline 1\nline 2\n</cross-session-message>"
        XCTAssertEqual(PeerMessagingService.body(of: content), "line 1\nline 2")
        XCTAssertEqual(PeerMessagingService.body(of: "plain"), "plain")
    }
}
