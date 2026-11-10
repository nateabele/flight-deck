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
        XCTAssertEqual(outcome.message, "peer send outcome unknown: Flight Deck did not answer within 45 s and may still deliver the message. "
            + "Do not resend it; an identical resend within 2 minutes is suppressed. Check with: flightdeck timeline The Plan")
        XCTAssertFalse(outcome.message.contains("timed out"))
    }

    func testAskTimeoutIsAlsoUnknownWithItsOwnSeconds() {
        let outcome = PeerDeadline.timeoutOutcome(for: WirePeerRequest(operation: "ask", target: "t", message: "q", timeout: 60))
        XCTAssertEqual(outcome.exitCode, 3)
        XCTAssertTrue(outcome.message.hasPrefix("peer ask outcome unknown: Flight Deck did not answer within 105 s"))
        XCTAssertTrue(outcome.message.hasSuffix("flightdeck timeline t"))
    }

    func testReadOnlyVerbsKeepAPlainTimeoutAndExitOne() {
        for operation in ["list", "receive", "whoami"] {
            let outcome = PeerDeadline.timeoutOutcome(for: WirePeerRequest(operation: operation))
            XCTAssertEqual(outcome.exitCode, 1)
            XCTAssertEqual(outcome.message, "peer \(operation) timed out after 45 s")
        }
    }
}
