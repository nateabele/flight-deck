import FleetKit
import Foundation

/// How long the CLI waits on Flight Deck for a peer request, and what it says when that runs out.
enum PeerDeadline {
    /// The app keeps working after the CLI quits, so this must outlast its inner timeouts:
    /// helper ready 10 s, then status 8 s, pending 8 s and send 8 s (PeerHelperProcess), which
    /// is 34 s, plus margin for a loaded machine. Giving up earlier reports a failure for a
    /// message that is still delivered afterwards.
    static let appWorkSeconds = 45

    /// Exit code for a send or ask whose outcome the CLI could not see. Distinct from 1
    /// (failed) and 2 (usage): the message may have been delivered, so the caller must not resend.
    static let unknownOutcomeExit: Int32 = 3

    /// An ask is held open by the app for its own timeout; the app's work comes on top.
    static func seconds(for request: WirePeerRequest) -> Int {
        appWorkSeconds + (request.timeout ?? 0)
    }

    /// The error text and exit code once `seconds(for:)` has passed with no answer.
    /// A send or ask may still land, so those say so; the read-only verbs just timed out.
    static func timeoutOutcome(for request: WirePeerRequest) -> (message: String, exitCode: Int32) {
        let target = request.target ?? "TARGET"
        let waited = seconds(for: request)
        switch request.operation {
        case "send":
            return ("peer send outcome unknown: Flight Deck did not answer within \(waited) s and may still deliver the message. "
                + "Do not resend it; an identical resend within 2 minutes is suppressed. Check with: flightdeck timeline \(target)",
                    unknownOutcomeExit)
        case "ask":
            return ("peer ask outcome unknown: Flight Deck did not answer within \(waited) s and may still deliver the question. "
                + "Do not resend it; an identical resend within 2 minutes is suppressed. Check with: flightdeck timeline \(target)",
                    unknownOutcomeExit)
        default:
            return ("peer \(request.operation) timed out after \(waited) s", 1)
        }
    }
}
