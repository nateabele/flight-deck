import Foundation

// The hook through which a canvas owned by an intake sends comments to that intake's thread. The canvas side never
// writes `intakes/<uuid>/commands.jsonl`: IntakeKit owns that encoding and the cross-process sequence lock, and
// Planning v2 (P1) supplies the conforming type. Until one is installed the canvas refuses the destination with
// `threads_unavailable` at the trusted click, so it never queues a message that could not be delivered.

/// What a thread receives. `messageID` is the dedup key: the receiver (ThreadRunner) drops a repeat, which is what makes
/// a retry after a lost acknowledgement safe. Delivery is exactly-once only because of that receiver-side dedup.
struct IntakeThreadMessage: Codable, Equatable {
    var intakeID: UUID
    var threadID: String
    var text: String
    /// Always "canvas".
    var source: String
    /// `send-comments` or `revise-selection`.
    var action: String
    var canvasID: String
    var checkpointID: String
    var elementID: String
    var subjectRevision: String
    var messageID: String
    /// The visual the comp's canvas was made for (its owner), so a thread the message opens is anchored to the block.
    var visualID: String = ""
}

protocol IntakeThreadInbox {
    /// Hands the message to the intake's command queue and returns only once it is durably appended. A throw means the
    /// handoff is not known to have happened; the canvas keeps its row and tries again with the same `messageID`.
    func deliver(_ m: IntakeThreadMessage) throws
}

/// A refusal the thread itself gives (it is closed, or unknown), as opposed to a transient failure: not retried.
/// `later`: the thread cannot take it right now (the intake is between states, or has no agent yet); the row stays queued
/// and is delivered again on a later drain, without counting toward the uncertain limit.
enum IntakeThreadInboxError: Error, Equatable { case rejected(String), later }
