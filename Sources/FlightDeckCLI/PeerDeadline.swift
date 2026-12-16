import FleetKit
import Foundation

/// How long the CLI waits on Flight Deck for a peer request, and what it says when that runs out.
enum PeerDeadline {
    /// The app keeps working after the CLI quits, so this must outlast its inner timeouts:
    /// helper ready 10 s, then status 8 s, pending 8 s and send 8 s (PeerHelperProcess), which
    /// is 34 s, plus margin for a loaded machine. Giving up earlier reports "unknown" for a
    /// message whose outcome the app would have known.
    static let appWorkSeconds = 45

    /// Exit code for a send or ask whose outcome the CLI could not see. Distinct from 1
    /// (failed) and 2 (usage): the message may have been delivered, or may still be.
    static let unknownOutcomeExit: Int32 = 3

    /// An ask is held open by the app for its own timeout; the app's work comes on top.
    static func seconds(for request: WirePeerRequest) -> Int {
        appWorkSeconds + (request.timeout ?? 0)
    }

    /// The error text and exit code once `seconds(for:)` has passed with no answer.
    /// A send or ask may still land, so those say so; the read-only verbs just timed out.
    static func timeoutOutcome(for request: WirePeerRequest) -> (message: String, exitCode: Int32) {
        let waited = seconds(for: request)
        guard ["send", "ask"].contains(request.operation) else {
            return ("peer \(request.operation) timed out after \(waited) s", 1)
        }
        return (unknownOutcome(for: request, why: "Flight Deck did not answer within \(waited) s"), unknownOutcomeExit)
    }

    /// The error text and exit code for an error the app answered with.
    static func refusal(code: String, message: String?, for request: WirePeerRequest) -> (message: String, exitCode: Int32) {
        guard code == WirePeerRequest.unknownOutcome else { return (message ?? code, 1) }
        return (unknownOutcome(for: request, why: message ?? "nothing confirmed it"), unknownOutcomeExit)
    }

    /// What the caller can do about it. The app sends an identical `send` again under the same id
    /// (`PeerSendDeduper`), and the receiver takes an id once. An `ask` has no such guard.
    private static func unknownOutcome(for request: WirePeerRequest, why: String) -> String {
        let check = "Check with: flightdeck timeline \(request.target ?? "TARGET")"
        return request.operation == "ask"
            ? "peer ask outcome unknown: \(why). The question may still arrive, so asking again can ask it twice. \(check)"
            : "peer send outcome unknown: \(why). The message may still arrive. \(check). "
                + "To send it again, use exactly the same command within 2 minutes: the message then arrives only once."
    }
}
