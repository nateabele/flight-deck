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
    private let input = CLIInputs.MessageSource(
        readFile: { path in
            guard path == "/m.txt" else { throw CLIUsageError("--file: cannot read \(path)") }
            return "line \"one\" $(x)\nline two\n"
        },
        readStdin: { "from stdin\n\n" })
    func testTimeoutAcceptsDurations() throws {
        for (raw, secs) in [("90", 90), ("90s", 90), ("2m", 120), ("1h", 3600), ("1m30s", 90)] {
            XCTAssertEqual(try PeerCLI.parse(["ask", "t", "q", "--timeout", raw])?.timeout, secs, raw)
        }
        for bad in ["", "m", "1x", "1s1m", "1m1m", "-5", "1.5s", "90 s", "99999999999999999999h"] {
            XCTAssertThrowsError(try PeerCLI.parse(["ask", "t", "q", "--timeout", bad]), bad)
        }
        XCTAssertThrowsError(try PeerCLI.parse(["ask", "t", "q", "--timeout", "2h"]), "range check kept")
        XCTAssertThrowsError(try PeerCLI.parse(["ask", "t", "q", "--timeout", "0s"]))
    }
    func testTimeoutErrorNamesTheAcceptedForms() {
        XCTAssertThrowsError(try PeerCLI.parse(["ask", "t", "q", "--timeout", "soon"])) { error in
            XCTAssertTrue((error as? CLIUsageError)?.message.contains("1m30s") == true)
        }
    }
    func testPeerLsIsListAlias() throws {
        XCTAssertEqual(try PeerCLI.parse(["ls"])?.operation, "list")
        XCTAssertEqual(try PeerCLI.parse(["list"])?.operation, "list")
        XCTAssertThrowsError(try PeerCLI.parse(["ls", "extra"]))
    }
    func testMessageFromFileAndStdin() throws {
        let fromFile = try XCTUnwrap(PeerCLI.parse(["send", "t", "--file", "/m.txt"], input: input))
        XCTAssertEqual(fromFile.message, "line \"one\" $(x)\nline two")
        XCTAssertEqual(try PeerCLI.parse(["ask", "t", "--file", "/m.txt", "--timeout", "2m"], input: input)?.message, fromFile.message)
        XCTAssertEqual(try PeerCLI.parse(["send", "t", "-"], input: input)?.message, "from stdin\n", "only one newline stripped")
        XCTAssertEqual(try PeerCLI.parse(["ask", "t", "-"], input: input)?.message, "from stdin\n")
        XCTAssertEqual(try PeerCLI.parse(["send", "t", "--", "-"], input: input)?.message, "-", "after -- it is literal")
    }
    func testCRLFStripsOnlyTheLineEnding() throws {
        // "\r\n" is one Character in Swift; dropping two would eat the last letter.
        let crlf = CLIInputs.MessageSource(readFile: { _ in "abc\r\n" }, readStdin: { "abc\r\n" })
        XCTAssertEqual(try PeerCLI.parse(["send", "t", "--file", "/m.txt"], input: crlf)?.message, "abc")
        XCTAssertEqual(try PeerCLI.parse(["send", "t", "-"], input: crlf)?.message, "abc")
    }
    func testMessageSourceIsExactlyOne() {
        XCTAssertThrowsError(try PeerCLI.parse(["send", "t", "hi", "--file", "/m.txt"], input: input))
        XCTAssertThrowsError(try PeerCLI.parse(["send", "t", "-", "--file", "/m.txt"], input: input))
        XCTAssertThrowsError(try PeerCLI.parse(["send", "t", "--file", "/missing"], input: input))
        XCTAssertThrowsError(try PeerCLI.parse(["send", "t"], input: input))
        XCTAssertThrowsError(try PeerCLI.parse(["receive", "--file", "/m.txt"], input: input))
    }
    func testEnvelopeBodyIsTheTextInside() {
        let content = "<cross-session-message from=\"uds:/tmp/x.sock\" from-name=\"A\" from-mode=\"prompting\">\nline 1\nline 2\n</cross-session-message>"
        XCTAssertEqual(PeerMessagingService.body(of: content), "line 1\nline 2")
        XCTAssertEqual(PeerMessagingService.body(of: "plain"), "plain")
    }
}
