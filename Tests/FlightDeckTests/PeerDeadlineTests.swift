import FleetKit
import XCTest
@testable import FlightDeck

final class PeerDeadlineTests: XCTestCase {
    func testDeadlineCoversTheAppsInnerTimeouts() {
        XCTAssertGreaterThan(PeerDeadline.appWorkSeconds, 10 + 8 + 8 + 8)
        XCTAssertEqual(PeerDeadline.seconds(for: WirePeerRequest(operation: "send", target: "t", message: "m")), 45)
        for operation in ["list", "receive", "whoami"] {
            XCTAssertEqual(PeerDeadline.seconds(for: WirePeerRequest(operation: operation)), 45)
        }
        XCTAssertEqual(PeerDeadline.seconds(for: WirePeerRequest(operation: "ask", target: "t", message: "q", timeout: 110)), 155)
    }

    func testSendTimeoutSaysOutcomeUnknownAndExitsThree() {
        let outcome = PeerDeadline.timeoutOutcome(for: WirePeerRequest(operation: "send", target: "The Plan", message: "m"))
        XCTAssertEqual(outcome.exitCode, 3)
        XCTAssertEqual(outcome.message, "peer send outcome unknown: Flight Deck did not answer within 45 s. The message may still arrive. "
            + "Check with: flightdeck timeline The Plan. To send it again, use exactly the same command within 2 minutes: "
            + "the message then arrives only once.")
        XCTAssertFalse(outcome.message.contains("timed out"))
    }

    func testAskTimeoutIsAlsoUnknownWithItsOwnSeconds() {
        let outcome = PeerDeadline.timeoutOutcome(for: WirePeerRequest(operation: "ask", target: "t", message: "q", timeout: 60))
        XCTAssertEqual(outcome.exitCode, 3)
        XCTAssertTrue(outcome.message.hasPrefix("peer ask outcome unknown: Flight Deck did not answer within 105 s"))
        XCTAssertTrue(outcome.message.hasSuffix("flightdeck timeline t"))
        XCTAssertTrue(outcome.message.contains("asking again can ask it twice"), "nothing suppresses a second ask")
    }

    /// The app says "unknown" itself when the other tab's inbox confirmed nothing in time.
    func testTheAppsUnknownOutcomeExitsThreeAndItsRefusalExitsOne() {
        let request = WirePeerRequest(operation: "send", target: "The Plan", message: "m")
        let unknown = PeerDeadline.refusal(code: WirePeerRequest.unknownOutcome, message: "outcome unknown: no confirmation", for: request)
        XCTAssertEqual(unknown.exitCode, 3)
        XCTAssertTrue(unknown.message.hasPrefix("peer send outcome unknown: no confirmation. The message may still arrive."))
        let failed = PeerDeadline.refusal(code: "peer_failed", message: "not delivered: no room", for: request)
        XCTAssertEqual(failed.exitCode, 1)
        XCTAssertEqual(failed.message, "not delivered: no room")
    }

    func testReadOnlyVerbsKeepAPlainTimeoutAndExitOne() {
        for operation in ["list", "receive", "whoami"] {
            let outcome = PeerDeadline.timeoutOutcome(for: WirePeerRequest(operation: operation))
            XCTAssertEqual(outcome.exitCode, 1)
            XCTAssertEqual(outcome.message, "peer \(operation) timed out after 45 s")
        }
    }
}
