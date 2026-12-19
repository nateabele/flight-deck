import FleetKit
import Foundation

/// How long the CLI waits on Flight Deck for a peer request, and what it says when that runs out.
enum PeerDeadline {
    /// The app keeps working after the CLI quits, so this must outlast its inner timeouts:
    /// helper ready 10 s, then status 8 s, pending 8 s and send 8 s (PeerHelperProcess), which
    /// is 34 s, and the first helper start also waits for the sweep of old helpers, up to 5 s
    /// (`PeerOrphans.sweep`: 3 s, then SIGKILL, then a little more): 39 s, plus margin for a
    /// loaded machine. Giving up earlier reports "unknown" for a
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
        return (unknownOutcome(for: request, said: "outcome unknown: Flight Deck did not answer within \(waited) s", once: false), unknownOutcomeExit)
    }

    /// The error text and exit code when Flight Deck went away after it had the request.
    static func connectionLost(for request: WirePeerRequest) -> (message: String, exitCode: Int32) {
        (unknownOutcome(for: request, said: "outcome unknown: Flight Deck closed the connection", once: false), unknownOutcomeExit)
    }

    /// The error text and exit code for an error the app answered with.
    static func refusal(code: String, message: String?, for request: WirePeerRequest) -> (message: String, exitCode: Int32) {
        guard [WirePeerRequest.unknownOutcome, WirePeerRequest.unknownOutcomeOnce].contains(code) else { return (message ?? code, 1) }
        return (unknownOutcome(for: request, said: message ?? "outcome unknown", once: code == WirePeerRequest.unknownOutcomeOnce),
                unknownOutcomeExit)
    }

    /// Only the app can say that a repeat is safe: it sends the same message again under the same id
    /// (`PeerSendDeduper`), it knows whether the receiver takes an id once, and it keeps the id on disk
    /// (`PeerSendJournal`) or says it could not. A command cannot know that it repeats an earlier one,
    /// so it cannot make the id itself. An `ask` has no such guard, and a command cut off from the app
    /// has no id kept.
    private static func unknownOutcome(for request: WirePeerRequest, said: String, once: Bool) -> String {
        let repeated = once && request.operation == "send"
            ? "The same command again within 2 minutes does not deliver it twice, also after Flight Deck restarts."
            : "Running the command again can deliver it twice."
        return "peer \(request.operation) \(said). The message may have arrived, or may still arrive. "
            + "Look first with: flightdeck timeline \(request.target ?? "TARGET"). \(repeated)"
    }
}
