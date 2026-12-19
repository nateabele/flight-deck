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
        XCTAssertEqual(outcome.message, "peer send outcome unknown: Flight Deck did not answer within 45 s. The message may have arrived, "
            + "or may still arrive. Look first with: flightdeck timeline The Plan. Running the command again can deliver it twice.")
        XCTAssertFalse(outcome.message.contains("timed out"))
    }

    func testAskTimeoutIsAlsoUnknownWithItsOwnSeconds() {
        let outcome = PeerDeadline.timeoutOutcome(for: WirePeerRequest(operation: "ask", target: "t", message: "q", timeout: 60))
        XCTAssertEqual(outcome.exitCode, 3)
        XCTAssertTrue(outcome.message.hasPrefix("peer ask outcome unknown: Flight Deck did not answer within 105 s"))
        XCTAssertTrue(outcome.message.contains("flightdeck timeline t. Running the command again can deliver it twice."))
    }

    /// A repeat is safe only for a send to a helper whose ids the app has kept; the app keeps them across a restart.
    /// Every other text says that it can arrive twice.
    func testTheTextPromisesOneArrivalOnlyWhereTheAppSaysSo() {
        let send = WirePeerRequest(operation: "send", target: "The Plan", message: "m")
        let ask = WirePeerRequest(operation: "ask", target: "The Plan", message: "m", timeout: 60)
        let safe = PeerDeadline.refusal(code: WirePeerRequest.unknownOutcomeOnce, message: "outcome unknown: x", for: send)
        XCTAssertEqual(safe.exitCode, 3)
        XCTAssertTrue(safe.message.hasPrefix("peer send outcome unknown: x."), safe.message)
        XCTAssertTrue(safe.message.contains("does not deliver it twice, also after Flight Deck restarts"), safe.message)
        XCTAssertFalse(safe.message.contains("unless"), safe.message)
        for outcome in [PeerDeadline.connectionLost(for: send), PeerDeadline.timeoutOutcome(for: send),
                        PeerDeadline.refusal(code: WirePeerRequest.unknownOutcome, message: "outcome unknown: x", for: send),
                        PeerDeadline.refusal(code: WirePeerRequest.unknownOutcomeOnce, message: "outcome unknown: x", for: ask)] {
            XCTAssertEqual(outcome.exitCode, 3)
            XCTAssertTrue(outcome.message.contains("flightdeck timeline The Plan"), outcome.message)
            XCTAssertTrue(outcome.message.contains("can deliver it twice"), outcome.message)
            XCTAssertFalse(outcome.message.contains("2 minutes"), outcome.message)
        }
        XCTAssertTrue(PeerCLI.help.contains("\"answered\""), "a send that answers an ask has no \"confirmed\"")
        XCTAssertFalse(PeerCLI.help.contains("arrives once"))
    }
    func testARefusalExitsOneWithItsReason() {
        let failed = PeerDeadline.refusal(code: "peer_failed", message: "not delivered: no room", for: WirePeerRequest(operation: "send", target: "t", message: "m"))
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
