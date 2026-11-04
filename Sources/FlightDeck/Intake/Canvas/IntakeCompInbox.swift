import Foundation
import CryptoKit
import IntakeKit

// The comps go-live seam (spec §8 "Annotations", errata R9): a comment sent from a comp's canvas lands in the comp's thread as
// `ThreadCommand.message(thread, text, messageID, source: "canvas", elementID, subjectRevision)` in `threads/commands.jsonl`.
// The app only appends; ThreadRunner folds it and runs the turn. One `messageID` is one line in the log however often the
// canvas redelivers it (a lost acknowledgement, a restart), because the append checks the whole log under its lock.

/// Which thread a comp's comments go to: the newest unresolved thread anchored to the visual, else one fixed per
/// (intake, visual) that the first comment opens. The canvas asks again for each comment, so a thread opened on the block
/// later takes the comments from then on.
enum CanvasCompThread {
    /// A name-based id (SHA-256 of the intake and visual, as a version-5-style UUID): the same thread every time, so a
    /// redelivery after a restart opens nothing twice.
    static func fixed(intake: UUID, visual: String) -> ThreadID {
        var bytes = Array(SHA256.hash(data: Data("flightdeck.comp-thread|\(intake.uuidString)|\(visual)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let uuid = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                               bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return ThreadID(raw: uuid)
    }

    static func thread(intake: UUID, visual: String, reader: any ThreadStoreReading) -> ThreadID {
        reader.threads().filter { $0.anchor.visualID == visual && $0.status != .resolved }.max { $0.createdAt < $1.createdAt }?.id
            ?? fixed(intake: intake, visual: visual)
    }
}

/// `IntakeThreadInbox` for the app. Built on closures over `IntakeService`, so a test drives it on a folder.
final class IntakeCompInbox: IntakeThreadInbox {
    /// Where an intake stands for comments: gone for good (unknown, released, discarded), not taking thread commands
    /// for now (it is not shaping), or open, with its folder.
    enum Target { case gone, waiting, open(URL) }
    let target: (UUID) -> Target
    /// The agent a thread the comments open starts with: the intake's integrator, as a thread the phone opens.
    let integrator: (UUID) -> ModelChoice?
    let reader: (UUID) -> (any ThreadStoreReading)?
    /// Starts the intake's ThreadRunner if none is live.
    let kick: (UUID) -> Void

    init(target: @escaping (UUID) -> Target, integrator: @escaping (UUID) -> ModelChoice?,
         reader: @escaping (UUID) -> (any ThreadStoreReading)?, kick: @escaping (UUID) -> Void) {
        self.target = target; self.integrator = integrator; self.reader = reader; self.kick = kick
    }

    func deliver(_ m: IntakeThreadMessage) throws {
        let folder: URL
        switch target(m.intakeID) {
        case .gone: throw IntakeThreadInboxError.rejected("unknown_intake")
        // Not a refusal: the canvas keeps the row and delivers it again later (D-M4).
        case .waiting: throw IntakeThreadInboxError.later
        case .open(let url): folder = url
        }
        guard let uuid = UUID(uuidString: m.threadID), !m.messageID.isEmpty else { throw IntakeThreadInboxError.rejected("unknown_thread") }
        let thread = ThreadID(raw: uuid)
        let record = reader(m.intakeID)?.threads().first { $0.id == thread }
        let message = ThreadCommand.message(thread, text: m.text, messageID: m.messageID, source: m.source,
                                            elementID: m.elementID.isEmpty ? nil : m.elementID,
                                            subjectRevision: m.subjectRevision.isEmpty ? nil : m.subjectRevision)
        var commands: [ThreadCommand] = []
        if record == nil {
            guard let agent = integrator(m.intakeID) else { throw IntakeThreadInboxError.later }
            commands.append(.open(thread, ThreadAnchor(visualID: m.visualID.isEmpty ? m.canvasVisualID : m.visualID, elementID: m.elementID.isEmpty ? nil : m.elementID),
                                  title: "Comments on the comp", agent: agent.agent, model: agent.model, effort: agent.effort))
        } else if record?.status == .resolved {
            // A comment is a new question: it reopens the conversation rather than being dropped by ThreadRunner.
            commands.append(.reopen(thread))
        }
        commands.append(message)
        let log = ThreadCommandStore(intakeDirectory: folder)
        // Everything checked against the whole log under one lock: a message already there (folded or not) appends nothing,
        // and neither does the open or reopen in front of it.
        let delivered = { (log: [ThreadCommand]) in log.contains { if case .message(_, _, m.messageID, _, _, _) = $0 { true } else { false } } }
        try log.append(commands) { command, existing in
            if delivered(existing) { return true }
            if case .open = command { return existing.contains { if case .open(thread, _, _, _, _, _) = $0 { true } else { false } } }
            return false
        }
        kick(m.intakeID)
    }
}

extension IntakeThreadMessage {
    /// The visual of the comp the message comes from: a comp's canvas is created for one visual, and its checkpoints are
    /// `<visualID>-r<n>`, which is what the message carries.
    var canvasVisualID: String? {
        guard let dash = checkpointID.range(of: "-r", options: .backwards), Int(checkpointID[dash.upperBound...]) != nil else { return nil }
        return String(checkpointID[..<dash.lowerBound])
    }
}
