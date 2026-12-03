import Foundation

/// A control message for ThreadRunner, one line of `threads/commands.jsonl` (R8). A separate
/// file from the tape's `commands.jsonl` on purpose: any unacked tape command wakes
/// IntakeRunner, whose switch is exhaustive, so a thread message there would wake the round
/// engine for nothing — and an older IntakeRunner would drop it. Only what reaches the plan
/// goes on the tape: `TapeCommand.applyThreadDiff`, and a `note` whose `source` is a thread.
///
/// Custom `Codable` with a flat `{"kind", "thread", …}` object, like `TapeCommand`: two
/// processes share this file, so its shape is fixed here rather than left to the compiler.
/// An unknown `kind` throws, so a line a later build wrote is dropped, never misread.
///
/// - `message`: `messageID` is the sender's id for this message — a phone retry or a canvas
///   redelivery carries the same one, and ThreadRunner runs one turn per id (R9). `source`,
///   `elementID` and `subjectRevision` are the canvas inbox's fields (P2b), nil until then.
/// - `decideDiff` records the human's ✓ or ✗ in the thread. An accept also puts
///   `applyThreadDiff` on the tape; this is how the diff's own state (`threads/`, written only
///   by ThreadRunner) learns of either answer.
/// - `repropose` runs one turn against the newest checkpoint for a stale diff.
/// - `pins` (P2b) mirrors a comp revision's canvas annotations into `visuals/<id>/r<n>/pins.json`,
///   so rounds and release read them without the canvas engine. The app reads them from the canvas
///   (`annotation.list`) and appends this; ThreadRunner, the one writer of `visuals/`, writes the
///   file. Addressed to the comp's thread (`CanvasCompThread.id`), which need not exist yet.
/// - `compEdited` (P2b): the human saved a restricted edit of a comp as canvas checkpoint
///   `<visualID>-r<revision>`; ThreadRunner makes it revision `revision` (export, snapshots,
///   manifest) and puts it in the block where the revision it was made from was, as a human edit.
/// - `stop` addresses no thread: the intake is being trashed or discarded, so ThreadRunner
///   cancels its running turns, runs no more, and exits (A-I1). The app follows it with SIGTERM
///   after a grace period, so an older runner that drops the line still stops.
/// - `stopTurn` is the human's Stop on ONE thread's running turn (the phone's button): that turn's agent
///   is cancelled and the turn ends, marked `stopped`, with nothing run again for it. The thread's
///   other turns, and every other thread, are untouched. Unlike `stop` it does not stop the runner.
///   A thread with no turn running ignores it, so a Stop that lost the race with the answer is no-op.
/// - The visual commands address a visual, not a thread (wave 2): `makeSuggested` was "Make it" on
///   a round's suggested visual; visuals need no approval now, so a stored one only queues a job
///   still suggested, and nothing sends it. `makePrimary` is the human's "Make primary" (ThreadRunner writes `block.json`); `snapshots`
///   says the app has drawn a final revision's snapshots into `visual-snapshots/<id>/r<n>/`, for
///   ThreadRunner to check and add to the revision.
public enum ThreadCommand: Codable, Equatable, Sendable {
    case open(ThreadID, ThreadAnchor, title: String, agent: AgentID, model: String, effort: String)
    case message(ThreadID, text: String, messageID: String, source: String?, elementID: String?, subjectRevision: String?)
    case answer(ThreadID, [StructuredAnswer], messageID: String)
    case setAutoAccept(ThreadID, Bool)
    case setAgent(ThreadID, AgentID, model: String, effort: String)
    case resolve(ThreadID)
    case reopen(ThreadID)
    case stopTurn(ThreadID)
    case repropose(ThreadID, diff: UUID)
    case decideDiff(ThreadID, diff: UUID, accept: Bool)
    /// N1: the human's typing replaced an accepted diff's change before it landed. The diff goes
    /// back to pending with `note` in the thread; an `applyThreadDiff` for it at or before
    /// `afterSeq` (a tape seq) no longer counts as its accept.
    case reopenDiff(ThreadID, diff: UUID, afterSeq: Int, note: String)
    case pins(ThreadID, visualID: String, revision: Int, pins: [VisualPin])
    /// `staged` (wave 2 fix, NEW-1): the edit was saved under that staging checkpoint, `revision` is
    /// the revision it was made from, and ThreadRunner gives it the next free number. nil on a line
    /// written before it: `revision` is then the number the app chose.
    case compEdited(ThreadID, visualID: String, revision: Int, staged: String? = nil)
    case stop
    case makeSuggested(visualID: String, job: String)
    case makePrimary(visualID: String, revision: Int)
    case snapshots(visualID: String, revision: Int)
    /// "Discard edit" on a staged comp edit that failed (round 5): its failure is dropped, so its tile
    /// goes; the staging checkpoint stays in the canvas.
    case discardEdit(visualID: String, staged: String)

    /// The `messageID` of the first message in a thread the phone opened with `token` (see
    /// `ThreadID.opened(byToken:)`): the token's string, so a retried send runs no second turn.
    public static func firstMessageID(token: UUID) -> String { token.uuidString }

    /// The thread the command addresses; nil for `stop`, which is the whole runner's, and for the
    /// visual commands.
    public var thread: ThreadID? {
        switch self {
        case .open(let t, _, _, _, _, _), .message(let t, _, _, _, _, _), .answer(let t, _, _), .setAutoAccept(let t, _),
             .setAgent(let t, _, _, _), .resolve(let t), .reopen(let t), .stopTurn(let t), .repropose(let t, _), .decideDiff(let t, _, _),
             .reopenDiff(let t, _, _, _), .pins(let t, _, _, _), .compEdited(let t, _, _, _):
            t
        case .stop, .makeSuggested, .makePrimary, .snapshots, .discardEdit: nil
        }
    }

    private enum Kind: String, Codable {
        case open, message, answer, setAutoAccept, setAgent, resolve, reopen, stopTurn, repropose, decideDiff, stop, reopenDiff
        case pins, compEdited
        case makeSuggested, makePrimary, snapshots, discardEdit
    }
    private enum CodingKeys: String, CodingKey {
        case kind, thread, anchor, title, agent, model, effort, text, messageID, source, elementID, subjectRevision
        case answers, on, diff, accept, afterSeq
        case visual, revision, pins
        case visualID, job, staged
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(Kind.self, forKey: .kind)
        switch kind {
        case .stop: self = .stop; return
        case .makeSuggested:
            self = .makeSuggested(visualID: try c.decode(String.self, forKey: .visualID), job: try c.decode(String.self, forKey: .job))
            return
        case .makePrimary:
            self = .makePrimary(visualID: try c.decode(String.self, forKey: .visualID), revision: try c.decode(Int.self, forKey: .revision))
            return
        case .snapshots:
            self = .snapshots(visualID: try c.decode(String.self, forKey: .visualID), revision: try c.decode(Int.self, forKey: .revision))
            return
        case .discardEdit:
            self = .discardEdit(visualID: try c.decode(String.self, forKey: .visualID), staged: try c.decode(String.self, forKey: .staged))
            return
        default: break
        }
        let thread = try c.decode(ThreadID.self, forKey: .thread)
        switch kind {
        case .stop, .makeSuggested, .makePrimary, .snapshots, .discardEdit: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "handled above")
        case .open:
            self = .open(thread, try c.decodeIfPresent(ThreadAnchor.self, forKey: .anchor) ?? .wholePlan,
                         title: try c.decode(String.self, forKey: .title), agent: try c.decode(AgentID.self, forKey: .agent),
                         model: try c.decode(String.self, forKey: .model), effort: try c.decode(String.self, forKey: .effort))
        case .message:
            self = .message(thread, text: try c.decode(String.self, forKey: .text),
                            messageID: try c.decode(String.self, forKey: .messageID),
                            source: try c.decodeIfPresent(String.self, forKey: .source),
                            elementID: try c.decodeIfPresent(String.self, forKey: .elementID),
                            subjectRevision: try c.decodeIfPresent(String.self, forKey: .subjectRevision))
        case .answer:
            self = .answer(thread, try c.decode([StructuredAnswer].self, forKey: .answers),
                           messageID: try c.decode(String.self, forKey: .messageID))
        case .setAutoAccept:
            self = .setAutoAccept(thread, try c.decode(Bool.self, forKey: .on))
        case .setAgent:
            self = .setAgent(thread, try c.decode(AgentID.self, forKey: .agent),
                             model: try c.decode(String.self, forKey: .model), effort: try c.decode(String.self, forKey: .effort))
        case .resolve: self = .resolve(thread)
        case .reopen: self = .reopen(thread)
        case .stopTurn: self = .stopTurn(thread)
        case .repropose: self = .repropose(thread, diff: try c.decode(UUID.self, forKey: .diff))
        case .decideDiff:
            self = .decideDiff(thread, diff: try c.decode(UUID.self, forKey: .diff), accept: try c.decode(Bool.self, forKey: .accept))
        case .reopenDiff:
            self = .reopenDiff(thread, diff: try c.decode(UUID.self, forKey: .diff), afterSeq: try c.decode(Int.self, forKey: .afterSeq),
                               note: try c.decode(String.self, forKey: .text))
        case .pins:
            self = .pins(thread, visualID: try c.decode(String.self, forKey: .visual), revision: try c.decode(Int.self, forKey: .revision),
                         pins: try c.decode([VisualPin].self, forKey: .pins))
        case .compEdited:
            self = .compEdited(thread, visualID: try c.decode(String.self, forKey: .visual), revision: try c.decode(Int.self, forKey: .revision),
                               staged: try c.decodeIfPresent(String.self, forKey: .staged))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(thread, forKey: .thread)
        switch self {
        case .stop:
            try c.encode(Kind.stop, forKey: .kind)
        case .makeSuggested(let visualID, let job):
            try c.encode(Kind.makeSuggested, forKey: .kind)
            try c.encode(visualID, forKey: .visualID)
            try c.encode(job, forKey: .job)
        case .makePrimary(let visualID, let revision):
            try c.encode(Kind.makePrimary, forKey: .kind)
            try c.encode(visualID, forKey: .visualID)
            try c.encode(revision, forKey: .revision)
        case .snapshots(let visualID, let revision):
            try c.encode(Kind.snapshots, forKey: .kind)
            try c.encode(visualID, forKey: .visualID)
            try c.encode(revision, forKey: .revision)
        case .discardEdit(let visualID, let staged):
            try c.encode(Kind.discardEdit, forKey: .kind)
            try c.encode(visualID, forKey: .visualID)
            try c.encode(staged, forKey: .staged)
        case .open(_, let anchor, let title, let agent, let model, let effort):
            try c.encode(Kind.open, forKey: .kind)
            try c.encode(anchor, forKey: .anchor)
            try c.encode(title, forKey: .title)
            try c.encode(agent, forKey: .agent)
            try c.encode(model, forKey: .model)
            try c.encode(effort, forKey: .effort)
        case .message(_, let text, let messageID, let source, let elementID, let subjectRevision):
            try c.encode(Kind.message, forKey: .kind)
            try c.encode(text, forKey: .text)
            try c.encode(messageID, forKey: .messageID)
            try c.encodeIfPresent(source, forKey: .source)
            try c.encodeIfPresent(elementID, forKey: .elementID)
            try c.encodeIfPresent(subjectRevision, forKey: .subjectRevision)
        case .answer(_, let answers, let messageID):
            try c.encode(Kind.answer, forKey: .kind)
            try c.encode(answers, forKey: .answers)
            try c.encode(messageID, forKey: .messageID)
        case .setAutoAccept(_, let on):
            try c.encode(Kind.setAutoAccept, forKey: .kind)
            try c.encode(on, forKey: .on)
        case .setAgent(_, let agent, let model, let effort):
            try c.encode(Kind.setAgent, forKey: .kind)
            try c.encode(agent, forKey: .agent)
            try c.encode(model, forKey: .model)
            try c.encode(effort, forKey: .effort)
        case .resolve:
            try c.encode(Kind.resolve, forKey: .kind)
        case .reopen:
            try c.encode(Kind.reopen, forKey: .kind)
        case .stopTurn:
            try c.encode(Kind.stopTurn, forKey: .kind)
        case .repropose(_, let diff):
            try c.encode(Kind.repropose, forKey: .kind)
            try c.encode(diff, forKey: .diff)
        case .decideDiff(_, let diff, let accept):
            try c.encode(Kind.decideDiff, forKey: .kind)
            try c.encode(diff, forKey: .diff)
            try c.encode(accept, forKey: .accept)
        case .reopenDiff(_, let diff, let afterSeq, let note):
            try c.encode(Kind.reopenDiff, forKey: .kind)
            try c.encode(diff, forKey: .diff)
            try c.encode(afterSeq, forKey: .afterSeq)
            try c.encode(note, forKey: .text)
        case .pins(_, let visual, let revision, let pins):
            try c.encode(Kind.pins, forKey: .kind)
            try c.encode(visual, forKey: .visual)
            try c.encode(revision, forKey: .revision)
            try c.encode(pins, forKey: .pins)
        case .compEdited(_, let visual, let revision, let staged):
            try c.encode(Kind.compEdited, forKey: .kind)
            try c.encode(visual, forKey: .visual)
            try c.encode(revision, forKey: .revision)
            try c.encodeIfPresent(staged, forKey: .staged)
        }
    }
}

/// One line of `threads/commands.jsonl`: the same `{seq, command}` envelope as the tape's
/// `CommandEnvelope`, so the locked append helper (Stream B) assigns seqs to both files alike
/// and ThreadRunner resumes from `threads/cursor` the way IntakeRunner resumes from
/// `ackedCommandSeq` (R5).
public struct ThreadCommandEnvelope: Codable, Equatable, Sendable {
    public var seq: Int
    public var command: ThreadCommand
    public init(seq: Int, command: ThreadCommand) {
        self.seq = seq
        self.command = command
    }
}
