import Foundation

/// A stop the round engine can land on. `draft`/`synthesis`/`encode`/`freshEyes`/`dedup` each
/// run exactly once per tape (round 0); `refine` and `polish` repeat 1...N, capped by
/// `RoundConfig.refinementCap`/`polishCap` plus whatever `.extend` has added on top (or `.trim`
/// taken off). `yourReview` and `revise` are never planned by the config: each send-back from
/// review (`TapeCommand.revise`) appends one pair, round k for revision k — the review checkpoint
/// no agent writes, then the one Revise round that reads it (spec §7.5). Declared in the order a
/// tape runs them, which `allCases` is relied on for (the board's stage order, and which stages a
/// shaping edit can still change).
public enum Stage: String, Codable, Sendable, CaseIterable {
    case draft, synthesis, refine, encode, polish, freshEyes, dedup, yourReview, revise
}

/// One send-back from review (spec §7.5): the reviewer's note and the tasks it is about, plus
/// what the reviewer did that the Revise round may not undo. The amended change set itself is
/// not here: the app leaves it, with its graph, in `TapeStore.revisionDirectory(number)`, and
/// the `.yourReview` round copies it into the review checkpoint.
public struct Revision: Codable, Equatable, Sendable {
    /// k, 1-based: the round of this revision's `.yourReview` and `.revise` checkpoints.
    public var number: Int
    public var note: String
    /// Node ids (`new:<tempId>` or an existing id) — the Revise round's scope.
    public var chosen: [String]
    /// Indices in the review checkpoint's change set that the reviewer edited: locked.
    public var locked: Set<Int>
    /// Ops the reviewer dropped; the patch may not add them back.
    public var droppedSignatures: [ChangeOp]
    public init(number: Int, note: String, chosen: [String], locked: Set<Int>, droppedSignatures: [ChangeOp]) {
        self.number = number
        self.note = note
        self.chosen = chosen
        self.locked = locked
        self.droppedSignatures = droppedSignatures
    }
}

/// How a review round's verdicts split, for the summary a human sees before deciding whether
/// to extend refinement.
public struct VerdictTally: Codable, Equatable, Sendable {
    public var agree: Int
    public var somewhat: Int
    public var disagree: Int
    public init(agree: Int = 0, somewhat: Int = 0, disagree: Int = 0) {
        self.agree = agree
        self.somewhat = somewhat
        self.disagree = disagree
    }
}

/// What `FailureDiagnosis` (Task 5) classified a harness failure as, and what the runner did
/// about it — shown to the human when a round paused instead of a clean stop.
public enum DiagnosisCategory: String, Codable, Sendable { case rateLimited, authExpired, timeout, harnessError, invalidOutput }

public struct Diagnosis: Codable, Equatable, Sendable {
    public var category: DiagnosisCategory
    public var detail: String
    public var action: String
    public init(category: DiagnosisCategory, detail: String, action: String) {
        self.category = category
        self.detail = detail
        self.action = action
    }
}

/// Whether a seat ran as requested, fell back to its slot's backup model, or failed outright.
public enum SlotStatus: String, Codable, Sendable { case ok, substituted, failed }

/// One seat's outcome within a round — the model that actually ran (`used`) may differ from
/// what the config asked for (`requested`) when a fallback fired.
public struct SlotOutcome: Codable, Equatable, Sendable {
    public var role: String            // "drafter", "synthesizer", "reviewer", "integrator", "encoder", "polisher"
    public var persona: DrafterPersona?
    public var used: ModelChoice
    public var requested: ModelChoice
    public var status: SlotStatus
    public var diagnosis: Diagnosis?
    public var sessionID: String?
    public init(role: String, persona: DrafterPersona? = nil, used: ModelChoice, requested: ModelChoice,
                status: SlotStatus, diagnosis: Diagnosis? = nil, sessionID: String? = nil) {
        self.role = role
        self.persona = persona
        self.used = used
        self.requested = requested
        self.status = status
        self.diagnosis = diagnosis
        self.sessionID = sessionID
    }
}

/// What one round actually produced — the durable payload a `Checkpoint` carries. Fields not
/// relevant to a given stage (e.g. `tally` outside review, `changeCount` in a draft round)
/// are left at their defaults rather than made stage-specific types,
/// so the shape stays uniform across the tape.
public struct RoundRecord: Codable, Equatable, Sendable {
    public var slots: [SlotOutcome]
    public var changeCount: Int?        // proposed changes (review/synthesis), ops.count (encode), or ops changed (polish/freshEyes/dedup, edges included)
    public var linesAdded: Int
    public var linesRemoved: Int
    public var sectionsChanged: [String]
    public var tally: VerdictTally?
    /// The human's notes this round consumed — every one pending when it started, since every
    /// stage's prompt carries them all.
    public var annotations: [PlanNote]
    public var note: String?
    /// The checkpoint whose mid-round edits could not be carried forward onto this round's plan
    /// (a merge conflict, or a merge tool that failed) — they are still there, unapplied. See
    /// `PlanLayers.conflictedEdits`.
    public var editConflict: Int?
    /// Polish, fresh-eyes and dedup: the dependency-edge share of `changeCount`
    /// (`PlanMetrics.edgesChanged`). nil for every other stage, and on a record written before
    /// it existed.
    public var edgesChanged: Int?
    public init(slots: [SlotOutcome] = [], changeCount: Int? = nil, linesAdded: Int = 0, linesRemoved: Int = 0,
                sectionsChanged: [String] = [], tally: VerdictTally? = nil, annotations: [PlanNote] = [], note: String? = nil,
                editConflict: Int? = nil, edgesChanged: Int? = nil) {
        self.slots = slots
        self.changeCount = changeCount
        self.linesAdded = linesAdded
        self.linesRemoved = linesRemoved
        self.sectionsChanged = sectionsChanged
        self.tally = tally
        self.annotations = annotations
        self.note = note
        self.editConflict = editConflict
        self.edgesChanged = edgesChanged
    }

    private enum CodingKeys: String, CodingKey {
        case slots, changeCount, linesAdded, linesRemoved, sectionsChanged, tally, annotations, note, editConflict,
             edgesChanged
    }

    /// Synthesized but for `annotations`, which a tape written before `PlanNote` holds as bare
    /// strings — those come back as the unanchored comments they were.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        slots = try c.decode([SlotOutcome].self, forKey: .slots)
        changeCount = try c.decodeIfPresent(Int.self, forKey: .changeCount)
        linesAdded = try c.decode(Int.self, forKey: .linesAdded)
        linesRemoved = try c.decode(Int.self, forKey: .linesRemoved)
        sectionsChanged = try c.decode([String].self, forKey: .sectionsChanged)
        tally = try c.decodeIfPresent(VerdictTally.self, forKey: .tally)
        annotations = try decodeNotes(c, .annotations) ?? []
        note = try c.decodeIfPresent(String.self, forKey: .note)
        editConflict = try c.decodeIfPresent(Int.self, forKey: .editConflict)
        edgesChanged = try c.decodeIfPresent(Int.self, forKey: .edgesChanged)
    }
}

/// `[PlanNote]` under `key`, or the pre-`PlanNote` `[String]` shape mapped through
/// `PlanNote.legacy`; nil when the key is absent.
private func decodeNotes<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) throws -> [PlanNote]? {
    guard c.contains(key) else { return nil }
    if let notes = try? c.decode([PlanNote].self, forKey: key) { return notes }
    return try c.decode([String].self, forKey: key).enumerated().map { PlanNote.legacy($1, index: $0) }
}

/// One entry on the tape. `id` is sequential starting at 1 and `parent` is the head it grew
/// from — both assigned by `RoundExecutor.run` from the tape it was handed (`writeCheckpoint`
/// only stores what it is given); `major` marks a stage boundary a "Continue to next major"
/// click is allowed to stop on.
public struct Checkpoint: Codable, Equatable, Sendable, Identifiable {
    public var id: Int
    public var parent: Int?
    public var stage: Stage
    public var round: Int
    public var major: Bool
    public var createdAt: Date
    public var record: RoundRecord
    /// When the round that produced this checkpoint started — `Tape.roundStartedAt`, copied in by
    /// the runner as it writes the checkpoint. Without it a round's duration could only be the
    /// gap since the previous checkpoint, which silently counts any time the tape sat paused
    /// before the round ran. nil on a checkpoint written before it existed.
    public var startedAt: Date?
    public init(id: Int, parent: Int? = nil, stage: Stage, round: Int, major: Bool, createdAt: Date, record: RoundRecord = RoundRecord(),
                startedAt: Date? = nil) {
        self.id = id
        self.parent = parent
        self.stage = stage
        self.round = round
        self.major = major
        // Round to milliseconds — see `millisecondRounded`'s doc comment.
        self.createdAt = millisecondRounded(createdAt)
        self.record = record
        self.startedAt = startedAt.map(millisecondRounded)
    }
}

/// `IntakeJSON`'s date strategy (ISO8601 with fractional seconds) only preserves millisecond
/// precision, so an unrounded `Date()` — which carries sub-millisecond precision on this
/// platform — would not equal itself after a save/load round trip through `TapeStore`. Same
/// fix as `Intake.init`'s createdAt rounding, applied here to every `Date` on `Checkpoint` and
/// `Tape`, since they all go through `TapeStore`.
private func millisecondRounded(_ date: Date) -> Date {
    let interval = date.timeIntervalSince1970
    return Date(timeIntervalSince1970: (interval * 1000).rounded() / 1000)
}

/// How far the runner is allowed to go before it stops and hands back to the human — the
/// live, adjustable counterpart to `RoundConfig.defaultPlay`.
public enum TapeTarget: String, Codable, Sendable { case none, nextMinor, nextMajor, review }

public enum RunnerStatus: String, Codable, Sendable { case idle, running, paused, failed, reachedReview, stopped }

/// The next round the runner is mid-way through, so a restart after a crash knows what was in
/// flight rather than re-deriving it from `TapePlanner` (which would run it as a fresh round,
/// not resume it).
public struct PlannedRound: Codable, Equatable, Sendable {
    public var stage: Stage
    public var round: Int
    public var major: Bool
    /// Refine only: a second model family reviews this round's plan too (coverage spec §3).
    /// Decided when the round starts and persisted in `Tape.roundInProgress`, so a later extend
    /// can't change what a running round is doing.
    public var crossCheck: Bool
    /// Where this round sits in its role's rotation (`RoundConfig.reviewers`): Refine round k and
    /// polish round k are `k - 1`; fresh eyes and dedup follow the last polish round, which only the
    /// planner knows. The default reads the round number, so every stage but those two is right
    /// wherever it is built from; `TapePlanner` sets the rest.
    public var rotation: Int
    public init(stage: Stage, round: Int, major: Bool, crossCheck: Bool = false, rotation: Int? = nil) {
        self.stage = stage
        self.round = round
        self.major = major
        self.crossCheck = crossCheck
        self.rotation = rotation ?? Self.defaultRotation(stage: stage, round: round)
    }

    private static func defaultRotation(stage: Stage, round: Int) -> Int {
        switch stage {
        case .refine, .polish: max(round - 1, 0)
        default: 0
        }
    }

    private enum CodingKeys: String, CodingKey { case stage, round, major, crossCheck, rotation }

    /// A `roundInProgress` written before cross-checks has no `crossCheck`: it wasn't one. Before
    /// rotations it has no `rotation` either: the round number says where it was.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stage = try c.decode(Stage.self, forKey: .stage)
        round = try c.decode(Int.self, forKey: .round)
        major = try c.decode(Bool.self, forKey: .major)
        crossCheck = try c.decodeIfPresent(Bool.self, forKey: .crossCheck) ?? false
        rotation = try c.decodeIfPresent(Int.self, forKey: .rotation) ?? Self.defaultRotation(stage: stage, round: round)
    }
}

/// The full state of one intake's shaping run: every checkpoint reached so far, plus the
/// live control state (`target`, `status`, pending commands) the app and the detached runner
/// both read and write. `head` is the tape's current position — linear for this plan; a
/// future branch feature would need something richer than "last element".
/// A seat of a stopped round that failed before the stop (`Tape.stopFailures`): its run, the
/// agent it ran, why (its `activity.json` error), and the agent whose fallback run took the seat
/// over, when one ran and did not fail.
public struct SeatFailure: Codable, Equatable, Sendable {
    public var run: String
    public var agent: AgentID
    public var detail: String
    public var replacedBy: AgentID?
    public init(run: String, agent: AgentID, detail: String, replacedBy: AgentID? = nil) {
        self.run = run; self.agent = agent; self.detail = detail; self.replacedBy = replacedBy
    }
}

public struct Tape: Codable, Equatable, Sendable {
    public var checkpoints: [Checkpoint]
    public var target: TapeTarget
    public var status: RunnerStatus
    public var pauseDiagnosis: Diagnosis?
    public var ackedCommandSeq: Int
    /// Rounds `.extend` added to `refinementCap` — negative once `.trim` has taken rounds off
    /// (`TapePlanner.apply` clamps it so the stage never plans fewer rounds than it has run).
    public var extraRefinement: Int
    /// `extraRefinement`, for `polishCap`.
    public var extraPolish: Int
    /// Notes queued for the next round (✎ and anchored highlights alike); the round that runs
    /// next consumes them all, and its record lists them.
    public var pendingNotes: [PlanNote]
    public var runnerPID: Int32?
    public var heartbeat: Date?
    public var roundInProgress: PlannedRound?
    /// When the runner started `roundInProgress` — set in the same save, cleared when the round
    /// lands (copied onto its checkpoint as `startedAt`) or is thrown away. Kept through a
    /// failure, so the failed round's duration is `failedAt − roundStartedAt`. `heartbeat` can't
    /// stand in: it is rewritten on every beat, so it means "last seen", never "round began".
    public var roundStartedAt: Date?
    /// When the last round failed; cleared when the next one starts.
    public var failedAt: Date?
    /// Every send-back from review, in order (`TapeCommand.revise`); `TapePlanner` plans one
    /// review checkpoint and one Revise round for each.
    public var revisions: [Revision]
    /// The seats that had already failed when ⏹ stopped the round in progress, read off their
    /// `activity.json` by the runner before it let the round go (`TapeStore.seatFailures`). A
    /// stopped round makes no checkpoint, so without this its failures were lost and the halt
    /// said only "You stopped planning." (intake 2F3E8975). Cleared when the next round starts.
    public var stopFailures: [SeatFailure]?

    public init(checkpoints: [Checkpoint] = [], target: TapeTarget = .none, status: RunnerStatus = .idle,
                pauseDiagnosis: Diagnosis? = nil, ackedCommandSeq: Int = 0, extraRefinement: Int = 0,
                extraPolish: Int = 0, pendingNotes: [PlanNote] = [], runnerPID: Int32? = nil,
                heartbeat: Date? = nil, roundInProgress: PlannedRound? = nil, roundStartedAt: Date? = nil,
                failedAt: Date? = nil, revisions: [Revision] = [], stopFailures: [SeatFailure]? = nil) {
        self.checkpoints = checkpoints
        self.target = target
        self.status = status
        self.pauseDiagnosis = pauseDiagnosis
        self.ackedCommandSeq = ackedCommandSeq
        self.extraRefinement = extraRefinement
        self.extraPolish = extraPolish
        self.pendingNotes = pendingNotes
        self.runnerPID = runnerPID
        self.heartbeat = heartbeat.map(millisecondRounded)
        self.roundInProgress = roundInProgress
        self.roundStartedAt = roundStartedAt.map(millisecondRounded)
        self.failedAt = failedAt.map(millisecondRounded)
        self.revisions = revisions
        self.stopFailures = stopFailures
    }

    private enum CodingKeys: String, CodingKey {
        case checkpoints, target, status, pauseDiagnosis, ackedCommandSeq, extraRefinement, extraPolish,
             pendingNotes, runnerPID, heartbeat, roundInProgress, roundStartedAt, failedAt, revisions, stopFailures
        /// Read-only: what `pendingNotes` was called when notes were bare strings.
        case pendingAnnotations
    }

    /// Synthesized but for the notes: a tape written before `PlanNote` has `pendingAnnotations`
    /// strings instead, migrated to unanchored comments — and saved back as `pendingNotes` by
    /// the runner's next write, since `encode` never writes the old key.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        checkpoints = try c.decode([Checkpoint].self, forKey: .checkpoints)
        target = try c.decode(TapeTarget.self, forKey: .target)
        status = try c.decode(RunnerStatus.self, forKey: .status)
        pauseDiagnosis = try c.decodeIfPresent(Diagnosis.self, forKey: .pauseDiagnosis)
        ackedCommandSeq = try c.decode(Int.self, forKey: .ackedCommandSeq)
        extraRefinement = try c.decode(Int.self, forKey: .extraRefinement)
        extraPolish = try c.decode(Int.self, forKey: .extraPolish)
        pendingNotes = try decodeNotes(c, .pendingNotes) ?? decodeNotes(c, .pendingAnnotations) ?? []
        runnerPID = try c.decodeIfPresent(Int32.self, forKey: .runnerPID)
        heartbeat = try c.decodeIfPresent(Date.self, forKey: .heartbeat)
        roundInProgress = try c.decodeIfPresent(PlannedRound.self, forKey: .roundInProgress)
        roundStartedAt = try c.decodeIfPresent(Date.self, forKey: .roundStartedAt)
        failedAt = try c.decodeIfPresent(Date.self, forKey: .failedAt)
        // A tape written before send-back has none.
        revisions = try c.decodeIfPresent([Revision].self, forKey: .revisions) ?? []
        stopFailures = try c.decodeIfPresent([SeatFailure].self, forKey: .stopFailures)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(checkpoints, forKey: .checkpoints)
        try c.encode(target, forKey: .target)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(pauseDiagnosis, forKey: .pauseDiagnosis)
        try c.encode(ackedCommandSeq, forKey: .ackedCommandSeq)
        try c.encode(extraRefinement, forKey: .extraRefinement)
        try c.encode(extraPolish, forKey: .extraPolish)
        try c.encode(pendingNotes, forKey: .pendingNotes)
        try c.encodeIfPresent(runnerPID, forKey: .runnerPID)
        try c.encodeIfPresent(heartbeat, forKey: .heartbeat)
        try c.encodeIfPresent(roundInProgress, forKey: .roundInProgress)
        try c.encodeIfPresent(roundStartedAt, forKey: .roundStartedAt)
        try c.encodeIfPresent(failedAt, forKey: .failedAt)
        if !revisions.isEmpty { try c.encode(revisions, forKey: .revisions) }
        try c.encodeIfPresent(stopFailures, forKey: .stopFailures)
    }

    public static let empty = Tape()

    public var head: Checkpoint? { checkpoints.last }
}

/// A control message the app sends to a detached runner via `commands.jsonl`. Custom
/// `Codable` (not synthesized) because the wire shape is a flat `{"kind", "text"?, "stage"?,
/// "by"?, "note"?, "id"?, "checkpoint"?, "markdown"?}` object rather than Swift's
/// associated-value enum encoding — the runner and app are separate processes and this is the
/// only channel between them, so the shape is fixed on purpose rather than left to whatever
/// the compiler happens to generate.
///
/// - `note` queues a `PlanNote` for the next round; `removeNote` withdraws a still-pending one;
///   `setNoteKind` retypes a still-pending one (a runner that predates it drops the line as an
///   unknown kind, and the note keeps the type it was queued with).
/// - `extend` adds rounds to a refine or polish cycle; `trim` removes ones that haven't started
///   (a separate kind rather than a negative `by`: a build without `trim` drops the line as an
///   unknown kind, where it would fold a negative extend unclamped, below rounds already run).
/// - `editPlan` carries the human's WHOLE edited markdown for one checkpoint (not a patch — the
///   runner never has to reconstruct it) and the runner stores it as that checkpoint's
///   `plan.user.md`. Markdown identical to the generated plan clears the layer. Send it on a
///   save, not per keystroke: every command is a line the runner re-reads.
/// - `applyThreadDiff` is an ask thread's accepted diff (R8): the whole edited plan for
///   `checkpoint`, like `editPlan`, plus the thread and diff it came from, and the runner stores
///   it exactly as it stores `editPlan`. The app appends it on ✓, or ThreadRunner when the thread
///   auto-accepts. A runner that predates it drops the
///   line as an unknown kind. Thread-only commands never come here: they go to
///   `threads/commands.jsonl` (`ThreadCommand`), which IntakeRunner never reads.
/// - `revise` is a send-back from review (spec §7.5): the revision whose review checkpoint and
///   one Revise round the runner then runs, back to review. The app writes the amended change set
///   to `TapeStore.revisionDirectory` first. A runner that predates it drops the line as an
///   unknown kind.
public enum TapeCommand: Codable, Equatable, Sendable {
    case step, nextMajor, toReview, pause, stop, extend(Stage, by: Int), trim(Stage, by: Int)
    case note(PlanNote), removeNote(UUID), editPlan(checkpoint: Int, markdown: String)
    case setNoteKind(UUID, NoteKind)
    case applyThreadDiff(thread: ThreadID, diff: UUID, checkpoint: Int, markdown: String)
    /// N1: an accepted diff whose change the human's typing replaced before it landed. The runner
    /// drops its source from `checkpoint`'s `plan.user.threads.json`; the plan is the typing's.
    case withdrawThreadEdit(thread: ThreadID, diff: UUID, checkpoint: Int)
    case revise(Revision)

    /// The old free-text ✎ — now an unanchored comment. Its id is derived from the text (see
    /// `PlanNote.legacy`), so it equals itself however many times it is built or decoded.
    public static func annotate(_ text: String) -> TapeCommand { .note(.legacy(text)) }

    /// `annotate` is decode-only: a `commands.jsonl` written before `PlanNote` may still hold one.
    private enum Kind: String, Codable {
        case step, nextMajor, toReview, pause, stop, annotate, extend, trim, note, removeNote, editPlan, setNoteKind
        case applyThreadDiff, withdrawThreadEdit, revise
    }
    private enum CodingKeys: String, CodingKey {
        case kind, text, stage, by, note, id, checkpoint, markdown, noteKind, thread, diff, revision
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .step: self = .step
        case .nextMajor: self = .nextMajor
        case .toReview: self = .toReview
        case .pause: self = .pause
        case .stop: self = .stop
        case .annotate: self = .annotate(try c.decode(String.self, forKey: .text))
        case .note: self = .note(try c.decode(PlanNote.self, forKey: .note))
        case .removeNote: self = .removeNote(try c.decode(UUID.self, forKey: .id))
        case .setNoteKind:
            self = .setNoteKind(try c.decode(UUID.self, forKey: .id), try c.decode(NoteKind.self, forKey: .noteKind))
        case .editPlan:
            self = .editPlan(checkpoint: try c.decode(Int.self, forKey: .checkpoint),
                             markdown: try c.decode(String.self, forKey: .markdown))
        case .applyThreadDiff:
            self = .applyThreadDiff(thread: try c.decode(ThreadID.self, forKey: .thread),
                                    diff: try c.decode(UUID.self, forKey: .diff),
                                    checkpoint: try c.decode(Int.self, forKey: .checkpoint),
                                    markdown: try c.decode(String.self, forKey: .markdown))
        case .withdrawThreadEdit:
            self = .withdrawThreadEdit(thread: try c.decode(ThreadID.self, forKey: .thread),
                                       diff: try c.decode(UUID.self, forKey: .diff),
                                       checkpoint: try c.decode(Int.self, forKey: .checkpoint))
        case .revise: self = .revise(try c.decode(Revision.self, forKey: .revision))
        case .extend:
            self = .extend(try c.decode(Stage.self, forKey: .stage), by: try c.decode(Int.self, forKey: .by))
        case .trim:
            self = .trim(try c.decode(Stage.self, forKey: .stage), by: try c.decode(Int.self, forKey: .by))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .step: try c.encode(Kind.step, forKey: .kind)
        case .nextMajor: try c.encode(Kind.nextMajor, forKey: .kind)
        case .toReview: try c.encode(Kind.toReview, forKey: .kind)
        case .pause: try c.encode(Kind.pause, forKey: .kind)
        case .stop: try c.encode(Kind.stop, forKey: .kind)
        case .note(let note):
            try c.encode(Kind.note, forKey: .kind)
            try c.encode(note, forKey: .note)
        case .removeNote(let id):
            try c.encode(Kind.removeNote, forKey: .kind)
            try c.encode(id, forKey: .id)
        case .setNoteKind(let id, let kind):
            try c.encode(Kind.setNoteKind, forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(kind, forKey: .noteKind)
        case .editPlan(let checkpoint, let markdown):
            try c.encode(Kind.editPlan, forKey: .kind)
            try c.encode(checkpoint, forKey: .checkpoint)
            try c.encode(markdown, forKey: .markdown)
        case .applyThreadDiff(let thread, let diff, let checkpoint, let markdown):
            try c.encode(Kind.applyThreadDiff, forKey: .kind)
            try c.encode(thread, forKey: .thread)
            try c.encode(diff, forKey: .diff)
            try c.encode(checkpoint, forKey: .checkpoint)
            try c.encode(markdown, forKey: .markdown)
        case .withdrawThreadEdit(let thread, let diff, let checkpoint):
            try c.encode(Kind.withdrawThreadEdit, forKey: .kind)
            try c.encode(thread, forKey: .thread)
            try c.encode(diff, forKey: .diff)
            try c.encode(checkpoint, forKey: .checkpoint)
        case .revise(let revision):
            try c.encode(Kind.revise, forKey: .kind)
            try c.encode(revision, forKey: .revision)
        case .extend(let stage, let by):
            try c.encode(Kind.extend, forKey: .kind)
            try c.encode(stage, forKey: .stage)
            try c.encode(by, forKey: .by)
        case .trim(let stage, let by):
            try c.encode(Kind.trim, forKey: .kind)
            try c.encode(stage, forKey: .stage)
            try c.encode(by, forKey: .by)
        }
    }
}

/// One line of `commands.jsonl`. `seq` is assigned by `TapeStore.appendCommand` (max existing
/// + 1) so the runner can resume reading from `tape.ackedCommandSeq` after a restart without
/// replaying commands it already folded in.
public struct CommandEnvelope: Codable, Equatable, Sendable {
    public var seq: Int
    public var command: TapeCommand
    public init(seq: Int, command: TapeCommand) {
        self.seq = seq
        self.command = command
    }
}
