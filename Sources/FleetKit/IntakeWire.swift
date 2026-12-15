import Foundation

/// One Flight Control intake as the Sessions list shows it — the coarse, sequenced part of the
/// phone's view of Flight Control (spec §6.1).
///
/// **Coarse on purpose.** Nothing here moves at agent-activity rate: it changes on a state
/// transition, a round starting or landing, an agent finishing, pause/resume, and release. The
/// live detail is `WireIntakeDetail`, fetched by request while a screen is open — putting it
/// here would record an event every two seconds per agent into the replay ring.
///
/// State-like values are `String`s, never enums: a state added on the Mac later must render
/// degraded on an older phone, not throw and end its socket.
public struct WireIntakeSummary: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    /// `IntakeTitle.lead`, computed on the Mac so both ends cut the intent identically.
    public var title: String
    /// `IntakeState` raw value.
    public var state: String
    /// The Mac's own rule (`IntakeService.needsAttention(_:)`), never re-derived on the phone.
    public var needsAttention: Bool
    /// `Preset` raw value (`bead` reads "Single task" on screen).
    public var preset: String?
    /// The board's NOW name — "Refine 2", "Clarify 1", "Triage", "Review".
    public var now: String?
    /// `RunnerStatus` raw value while shaping.
    public var runStatus: String?
    /// When the current in-the-air or paused-for interval started (Mac clock).
    public var clockSince: Date?
    /// The round in flight only.
    public var agentsDone: Int?
    public var agentsTotal: Int?
    /// `needsAnswers` only: the open round's question count.
    public var questionCount: Int?
    /// `released`/`partiallyReleased` only.
    public var releasedTaskCount: Int?
    /// `released`/`partiallyReleased` only: where the released tasks stand, from their live status
    /// (`IntakeDisplayStatus`): `executing`, `blocked`, `waiting`, `paused` or `completed`. Release
    /// only means planning finished, so a phone words the intake from this, not from `state`. nil
    /// from a Mac that predates it, while the Mac has no tasks to follow, and for every other
    /// state. A phone that predates a value reads it as unknown and falls back to the state's word.
    public var execution: String?
    /// `execution == "waiting"` only: what the intake waits on outside itself, the titles of the
    /// tasks it depends on that are not closed ("Sign-off", "Sign-off +1"). nil when it waits on
    /// nothing outside it, and from a Mac that predates it.
    public var waitingOn: String?
    /// `execution == "landing"` only: true when the landing has stopped and waits on the person. Its own
    /// field because `needsAttention` is about the intake, and is always true for a partial release. nil
    /// when nothing lands and from a Mac that predates landings.
    public var landingNeedsYou: Bool?
    /// `released`/`partiallyReleased` only: how many of `releasedTaskCount` are closed; nil until the
    /// Mac has read them.
    public var releasedTasksDone: Int?
    /// Orders "newest first" within a group on the phone.
    public var createdAt: Date
    /// How many of the intake's ask threads wait on the human (`needsYou`): the fleet list's
    /// badge. nil from a Mac without threads, and from this one until they ship.
    public var threadsNeedingYou: Int?
    /// `WireHalt.kind` and `reason` when planning is halted, so the Sessions row can say why.
    /// nil while nothing is halted and from a Mac that predates halt status.
    public var haltKind: String?
    public var haltReason: String?
    /// The open tabs that work for this intake (`Session.intake` on the Mac), in the project's
    /// order, so the phone groups the same tabs the sidebar does, its done agents included. nil
    /// from a Mac that predates it; the phone then groups by the live swarm's agents alone.
    public var sessions: [UUID]?

    public init(
        id: UUID, title: String, state: String, needsAttention: Bool, preset: String? = nil,
        now: String? = nil, runStatus: String? = nil, clockSince: Date? = nil,
        agentsDone: Int? = nil, agentsTotal: Int? = nil, questionCount: Int? = nil,
        releasedTaskCount: Int? = nil, createdAt: Date, threadsNeedingYou: Int? = nil,
        haltKind: String? = nil, haltReason: String? = nil,
        execution: String? = nil, releasedTasksDone: Int? = nil, waitingOn: String? = nil,
        landingNeedsYou: Bool? = nil
    ) {
        self.id = id; self.title = title; self.state = state; self.needsAttention = needsAttention
        self.preset = preset; self.now = now; self.runStatus = runStatus; self.clockSince = clockSince
        self.agentsDone = agentsDone; self.agentsTotal = agentsTotal
        self.questionCount = questionCount; self.releasedTaskCount = releasedTaskCount
        self.createdAt = createdAt
        self.threadsNeedingYou = threadsNeedingYou
        self.haltKind = haltKind; self.haltReason = haltReason
        self.execution = execution; self.releasedTasksDone = releasedTasksDone; self.waitingOn = waitingOn
        self.landingNeedsYou = landingNeedsYou
    }

    /// The word for an `execution` value, the same as the Mac's (`IntakeDisplayStatus.Execution.word`);
    /// nil for a value this build does not know, so a newer Mac's status degrades to the state's word.
    public static func executionWord(_ execution: String?) -> String? {
        switch execution {
        case "executing": "Executing"
        case "starting": "Starting"
        case "blocked": "Blocked"
        case "waitingOnYou": "Waiting on you"
        case "stalled": "Stalled"
        case "unstaffed": "Unstaffed"
        case "waiting": "Waiting on gate"
        case "paused": "Paused"
        case "landing": "Landing"
        case "completed": "Completed"
        default: nil
        }
    }

    /// What a released intake says: its tasks' status, with the warning kept for a partial release.
    /// nil when there is none to give, and the caller falls back to the state's own word.
    public var statusWord: String? {
        guard let word = Self.executionWord(execution) else { return nil }
        return state == "partiallyReleased" ? "Partially released · \(word)" : word
    }
}

/// Everything the intake screen shows, fetched by `FleetRequest.intakeDetail` and polled while
/// the screen is open (spec §6.2). **Nothing here depends on the Mac's clock** except
/// `servedAt`: running clocks travel as start DATES, so the encoded detail — and its `etag` —
/// stays byte-identical while nothing happens, and an idle poll costs a few dozen bytes.
public struct WireIntakeDetail: Codable, Equatable, Sendable {
    public var etag: String
    public var project: UUID
    public var summary: WireIntakeSummary
    public var intent: String
    public var progress: [WireProgressPhase]
    public var board: WireBoard?
    public var agents: [WireAgent]
    public var rounds: [WireRound]
    public var questions: WireQuestions?
    public var choice: WireChoice?
    public var failure: WireFailure?
    public var pendingNotes: Int
    public var halt: String?
    public var headCheckpoint: Int?
    public var servedAt: Date
    /// true from a Mac that accepts `intake.*` commands — the phone's ONLY licence to send them;
    /// an older Mac drops the socket on an unknown command. nil from a Phase-1 Mac.
    public var steer: Bool?
    /// true from a Mac that accepts `intake.choose` — the phone's licence to offer the fidelity
    /// chooser, separate from `steer` because a Mac that steers but predates this would drop
    /// the socket on the unknown op. nil from such a Mac, and the phone says to choose on the Mac.
    public var choose: Bool?
    /// true from a Mac that accepts `intake.setNoteKind` — the phone's licence to retype a note
    /// from its row. nil from an older Mac, which would drop the socket on the unknown op; the
    /// phone then offers nothing it can't send.
    public var noteKind: Bool?
    /// The round configuration the intake is actually running (a customized one included), once
    /// a fidelity is chosen; nil before that, and from a Mac that predates the phone inspector.
    public var roundConfig: WireRoundConfig?
    /// true from a Mac that accepts `intake.start` and `intake.rounds` — the phone's licence to
    /// edit the Rounds inspector, separate from `choose` and `steer` for the same reason `choose`
    /// is separate from `steer`: an older Mac drops the socket on an op it does not know. nil
    /// from such a Mac, and the inspector stays read-only.
    public var editRounds: Bool?
    /// What the phone builds the inspector's menus from; sent with `editRounds`, while a
    /// fidelity is being chosen or the intake is shaping.
    public var roundsMenu: WireRoundsMenu?
    /// What shaping has already run, so the inspector shows those roles locked; shaping only.
    public var roundsLock: WireRoundsLock?
    /// true from a Mac that accepts `intake.answer` — the phone's licence to answer clarifying
    /// questions by choosing. Separate from `steer` for the same reason `choose` is: an older Mac
    /// drops the socket on an op it does not know. nil from such a Mac, and the phone says to
    /// answer on the Mac.
    public var structuredQuestions: Bool?
    /// true from a Mac that accepts the ask-thread ops (`intake.thread.*`, `intake.diff.decide`)
    /// — the phone's licence to offer Ask. Separate from `steer` for the same reason `choose` is:
    /// an older Mac drops the socket on an op it does not know. nil from such a Mac.
    public var threads: Bool?
    /// true from a Mac that answers `intake.visual.fetch` — the phone's licence to draw a plan's
    /// visual blocks. Separate for the same reason: an older Mac drops the socket on an op it does
    /// not know. nil from such a Mac, and from this one until visuals ship.
    public var visuals: Bool?
    /// Why planning stopped and what can be done about it; nil while nothing is halted and from
    /// a Mac that predates halt status. (`halt` above is the unrelated "pausing"/"stopping".)
    public var halted: WireHalt?
    /// true from a Mac that answers `intake.retry` — the phone's licence to offer Retry, separate
    /// from `steer` because an older Mac drops the socket on an op it does not know.
    public var retry: Bool?
    /// true from a Mac that answers `intake.review` and accepts `intake.reviewOp`, `intake.release`
    /// and `intake.sendBack` — the phone's licence to offer Review and Release. Separate from
    /// `steer` for the same reason `choose` is: an older Mac drops the socket on an op it does
    /// not know. nil from such a Mac, and the phone says to review on the Mac.
    public var review: Bool?
    /// Moves with every review edit made on the Mac (a drop, a confirm, a field), which `etag`
    /// would otherwise miss while the phone shows the review: a changed tag is the phone's cue to
    /// read `intake.review` again. Once released it moves with the tasks' live status and their
    /// agents' blocks instead. nil in every other state.
    public var reviewTag: String?
    /// true from a Mac that stores canvas comps (P2b): a comp revision's `export/` pages, one per state
    /// (`<screen>@<viewport>.html`), are fetched through `intake.visualFetch` like any revision file and
    /// shown live. The phone's licence to open a comp's page for the chosen state and size. nil from an
    /// older Mac, and the phone treats a comp like any other visual.
    public var comps: Bool?
    /// true from a Mac whose plan editor draws `fd-arch` blocks (the plan architecture view): the phone's
    /// licence to draw one in the plan reader. Needs no fetch, so it is not tied to `visuals`. nil from an
    /// older Mac, and the phone leaves the fence a code block.
    public var arch: Bool?
    /// true from a Mac that accepts `intake.blockerReply` — the phone's licence to answer a
    /// released task's blocked agent. Separate for the same reason `choose` is: an older Mac
    /// drops the socket on an op it does not know. nil from such a Mac, and the phone shows the
    /// block without a form.
    public var blockerReply: Bool?
    /// true from a Mac that accepts `intake.thread.stop` — the phone's licence to show Stop on a
    /// thread's running turn. Separate from `threads` for the reason `blockerReply` is: an older
    /// Mac drops the socket on an op it does not know. nil from such a Mac, and the phone shows
    /// no Stop button.
    public var threadStop: Bool?

    public init(
        etag: String, project: UUID, summary: WireIntakeSummary, intent: String,
        progress: [WireProgressPhase] = [], board: WireBoard? = nil, agents: [WireAgent] = [],
        rounds: [WireRound] = [], questions: WireQuestions? = nil, choice: WireChoice? = nil,
        failure: WireFailure? = nil, pendingNotes: Int = 0, halt: String? = nil,
        headCheckpoint: Int? = nil, servedAt: Date, steer: Bool? = nil, choose: Bool? = nil, noteKind: Bool? = nil,
        roundConfig: WireRoundConfig? = nil, editRounds: Bool? = nil,
        roundsMenu: WireRoundsMenu? = nil, roundsLock: WireRoundsLock? = nil,
        structuredQuestions: Bool? = nil, threads: Bool? = nil,
        visuals: Bool? = nil, halted: WireHalt? = nil, retry: Bool? = nil,
        review: Bool? = nil, reviewTag: String? = nil, comps: Bool? = nil,
        arch: Bool? = nil, blockerReply: Bool? = nil, threadStop: Bool? = nil
    ) {
        self.etag = etag; self.project = project; self.summary = summary; self.intent = intent
        self.progress = progress; self.board = board; self.agents = agents; self.rounds = rounds
        self.questions = questions; self.choice = choice; self.failure = failure
        self.pendingNotes = pendingNotes; self.halt = halt; self.headCheckpoint = headCheckpoint
        self.servedAt = servedAt; self.steer = steer; self.choose = choose; self.noteKind = noteKind
        self.roundConfig = roundConfig
        self.editRounds = editRounds; self.roundsMenu = roundsMenu; self.roundsLock = roundsLock
        self.structuredQuestions = structuredQuestions
        self.threads = threads
        self.visuals = visuals
        self.halted = halted
        self.retry = retry
        self.review = review
        self.reviewTag = reviewTag
        self.comps = comps
        self.arch = arch
        self.blockerReply = blockerReply
        self.threadStop = threadStop
    }
}

/// Why planning stopped and what the person can do about it. Strings, not enums, so a newer Mac's kinds/actions degrade on an older phone.
public struct WireHalt: Codable, Equatable, Sendable {
    /// "roundFailed" | "intakeFailed" | "interrupted" | "paused" | "stopped" | "rateLimited"
    public var kind: String
    /// e.g. "Polish 5 failed".
    public var title: String
    /// e.g. "Harness error: There was a network issue connecting to the server…".
    public var reason: String
    /// The runner's `FailureDiagnosis` action, verbatim.
    public var whatToDo: String?
    /// failedAt / paused-at, for a "halted for" clock.
    public var since: Date?
    /// The seat that failed, when one did.
    public var slot: WireHaltSlot?
    /// Tail of the failed agent's stderr+stdout (capped, the end kept).
    public var output: String?
    /// Ordered: "retry", "retryOther", "toReview", "resume", "showOutput" … only what the Mac
    /// would accept right now.
    public var actions: [String]

    public init(
        kind: String, title: String, reason: String, whatToDo: String? = nil, since: Date? = nil,
        slot: WireHaltSlot? = nil, output: String? = nil, actions: [String] = []
    ) {
        self.kind = kind; self.title = title; self.reason = reason; self.whatToDo = whatToDo
        self.since = since; self.slot = slot; self.output = output; self.actions = actions
    }
}

public struct WireHaltSlot: Codable, Equatable, Sendable {
    /// "polisher"
    public var role: String
    /// Human label of the harness/model/effort that ran, e.g. "Gemini 3 Pro · high".
    public var ran: String
    /// Raw agent id, e.g. "gemini".
    public var harness: String?
    public var model: String?
    /// `Stage` rawValue of the failed round.
    public var stage: String?
    /// Index into that stage's slots in `RoundConfig`, so the rounds editor can target it.
    public var slotIndex: Int?

    public init(
        role: String, ran: String, harness: String? = nil, model: String? = nil,
        stage: String? = nil, slotIndex: Int? = nil
    ) {
        self.role = role; self.ran = ran; self.harness = harness; self.model = model
        self.stage = stage; self.slotIndex = slotIndex
    }
}

/// One phase line of the pre-shaping progress list (label plus its timing/detail text).
public struct WireProgressPhase: Codable, Equatable, Sendable {
    public var label: String
    public var detail: String

    public init(label: String, detail: String) {
        self.label = label; self.detail = detail
    }
}

/// The route board, mirroring the Mac's `BoardModel` as plain values.
public struct WireBoard: Codable, Equatable, Sendable {
    public var slots: [WireSlot]
    public var nowName: String
    public var nowChip: String
    public var clockCaption: String
    public var clockSince: Date?
    public var clockText: String?
    public var stopsAt: String
    public var stopSlotID: String?
    public var callingAt: String
    public var convergence: WireConvergence?
    public var defaultPlay: String
    /// The transport keys this tape allows right now; nil from a Phase-1 Mac.
    public var controls: WireControls?

    public init(
        slots: [WireSlot] = [], nowName: String, nowChip: String, clockCaption: String,
        clockSince: Date? = nil, clockText: String? = nil, stopsAt: String,
        stopSlotID: String? = nil, callingAt: String, convergence: WireConvergence? = nil,
        defaultPlay: String, controls: WireControls? = nil
    ) {
        self.slots = slots; self.nowName = nowName; self.nowChip = nowChip
        self.clockCaption = clockCaption; self.clockSince = clockSince; self.clockText = clockText
        self.stopsAt = stopsAt; self.stopSlotID = stopSlotID; self.callingAt = callingAt
        self.convergence = convergence; self.defaultPlay = defaultPlay; self.controls = controls
    }
}

/// The Mac's `TransportRules`, as strings; nil from a Phase-1 Mac. `enabled` names the keys the
/// Mac would accept now (`step`, `nextMajor`, `toReview`, `pause`, `stop`, `extend`, `trim`), so
/// the phone never offers one it would refuse; an unknown name from a newer Mac is ignored.
/// `extendStage`/`trimStage` are the stage + and − act on; `cycleName` and `cyclePlanned` name
/// that cycle and its planned round count for the ± label.
public struct WireControls: Codable, Equatable, Sendable {
    public var enabled: [String]
    public var extendStage: String?
    public var trimStage: String?
    public var cycleName: String?
    public var cyclePlanned: Int?

    public init(enabled: [String], extendStage: String? = nil, trimStage: String? = nil,
                cycleName: String? = nil, cyclePlanned: Int? = nil) {
        self.enabled = enabled; self.extendStage = extendStage; self.trimStage = trimStage
        self.cycleName = cycleName; self.cyclePlanned = cyclePlanned
    }
}

/// One stop on the board. `state` is done|live|future|failed, kept a string so a newer Mac's
/// state renders degraded on an older phone.
public struct WireSlot: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var code: String
    public var state: String
    public var major: Bool
    public var group: String?
    public var checkpoint: Int?
    public var duration: TimeInterval?
    public var flagged: Bool

    public init(
        id: String, name: String, code: String, state: String, major: Bool = false,
        group: String? = nil, checkpoint: Int? = nil, duration: TimeInterval? = nil,
        flagged: Bool = false
    ) {
        self.id = id; self.name = name; self.code = code; self.state = state; self.major = major
        self.group = group; self.checkpoint = checkpoint; self.duration = duration
        self.flagged = flagged
    }
}

/// The board's convergence readout: a word, its tone, and the sparkline of change counts.
public struct WireConvergence: Codable, Equatable, Sendable {
    public var word: String
    public var amber: Bool
    public var spark: [Double]

    public init(word: String, amber: Bool = false, spark: [Double] = []) {
        self.word = word; self.amber = amber; self.spark = spark
    }
}

/// One agent row — `SeatRowModel` built on the Mac at a fixed instant. `glyph` is
/// queued|running|done|failed|fallback|needsYou.
public struct WireAgent: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var glyph: String
    public var role: String
    public var identity: String
    public var headline: String?
    public var action: String?
    public var steps: String?
    public var contextFraction: Double?
    public var footprint: [WireFootprint]
    public var result: String?
    public var cost: Double?
    public var startedAt: Date?
    public var lastEventAt: Date?
    public var rateLimitedAt: Date?
    public var duration: TimeInterval?
    public var fallback: String?
    public var failure: String?

    public init(
        id: String, glyph: String, role: String, identity: String, headline: String? = nil,
        action: String? = nil, steps: String? = nil, contextFraction: Double? = nil,
        footprint: [WireFootprint] = [], result: String? = nil, cost: Double? = nil,
        startedAt: Date? = nil, lastEventAt: Date? = nil, rateLimitedAt: Date? = nil,
        duration: TimeInterval? = nil, fallback: String? = nil, failure: String? = nil
    ) {
        self.id = id; self.glyph = glyph; self.role = role; self.identity = identity
        self.headline = headline; self.action = action; self.steps = steps
        self.contextFraction = contextFraction; self.footprint = footprint; self.result = result
        self.cost = cost; self.startedAt = startedAt; self.lastEventAt = lastEventAt
        self.rateLimitedAt = rateLimitedAt; self.duration = duration; self.fallback = fallback
        self.failure = failure
    }
}

/// How many files an agent touched under one top-level directory.
public struct WireFootprint: Codable, Equatable, Sendable {
    public var dir: String
    public var count: Int

    public init(dir: String, count: Int) {
        self.dir = dir; self.count = count
    }
}

/// One landed round — the Mac's `Checkpoint` plus its `RoundRecord`. `outcome` is
/// ok|fallback|failed.
public struct WireRound: Codable, Equatable, Sendable {
    public var checkpoint: Int
    public var name: String
    public var code: String
    public var stage: String
    public var startedAt: Date?
    public var landedAt: Date
    public var outcome: String
    public var changeCount: Int?
    public var linesAdded: Int
    public var linesRemoved: Int
    public var verdicts: WireVerdicts?
    public var note: String?
    public var sectionsChanged: [String]
    public var agents: [WireRoundAgent]
    public var notesConsumed: [WireNote]

    public init(
        checkpoint: Int, name: String, code: String, stage: String, startedAt: Date? = nil,
        landedAt: Date, outcome: String, changeCount: Int? = nil, linesAdded: Int = 0,
        linesRemoved: Int = 0, verdicts: WireVerdicts? = nil, note: String? = nil,
        sectionsChanged: [String] = [], agents: [WireRoundAgent] = [],
        notesConsumed: [WireNote] = []
    ) {
        self.checkpoint = checkpoint; self.name = name; self.code = code; self.stage = stage
        self.startedAt = startedAt; self.landedAt = landedAt; self.outcome = outcome
        self.changeCount = changeCount; self.linesAdded = linesAdded
        self.linesRemoved = linesRemoved; self.verdicts = verdicts; self.note = note
        self.sectionsChanged = sectionsChanged; self.agents = agents
        self.notesConsumed = notesConsumed
    }
}

/// How the reviewer's suggestions were received in a round.
public struct WireVerdicts: Codable, Equatable, Sendable {
    public var agreed: Int
    public var somewhat: Int
    public var declined: Int

    public init(agreed: Int, somewhat: Int, declined: Int) {
        self.agreed = agreed; self.somewhat = somewhat; self.declined = declined
    }
}

/// One agent's line in a landed round. `status` is ok|substituted|failed.
public struct WireRoundAgent: Codable, Equatable, Sendable {
    public var role: String
    public var ran: String
    public var status: String
    public var detail: String?

    public init(role: String, ran: String, status: String, detail: String? = nil) {
        self.role = role; self.ran = ran; self.status = status; self.detail = detail
    }
}

/// A note on the plan — the Mac's `PlanNote`; `kind` is the `NoteKind` raw value.
public struct WireNote: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var kind: String
    public var text: String
    public var quote: String?
    public var section: String?
    public var consumed: Bool
    public var blockIndex: Int?
    /// The checkpoint whose plan the note was written on, and that round's name ("Draft ·
    /// Round 0"). A note is pinned to this version: on any other it is listed with the version
    /// and its quote rather than placed in the text. nil for a note about the whole plan, and
    /// from a Mac that predates pinning.
    public var checkpoint: Int?
    public var version: String?

    public init(
        id: UUID, kind: String, text: String, quote: String? = nil, section: String? = nil,
        consumed: Bool = false, blockIndex: Int? = nil, checkpoint: Int? = nil, version: String? = nil
    ) {
        self.id = id; self.kind = kind; self.text = text; self.quote = quote
        self.section = section; self.consumed = consumed; self.blockIndex = blockIndex
        self.checkpoint = checkpoint; self.version = version
    }
}

/// The clarify round's questions: `open` is nil when none are waiting on the user.
public struct WireQuestions: Codable, Equatable, Sendable {
    public var open: [String]?
    public var answered: [WireExchange]
    /// Index of the open exchange: an answer names it so one typed against an earlier round is
    /// refused (`stale_questions`) instead of landing on this round's different questions. nil
    /// from a Mac that predates structured questions.
    public var round: Int?
    /// The open round as choices (a legacy string round arrives as text questions), so the phone
    /// has one shape to render. `open` stays for a phone that predates this field.
    public var structured: [WireStructuredQuestion]?
    /// The open round's `questionsDigest`: what it asks, not where it sits. `round` alone is not
    /// unique — the Mac's retry clears the exchanges, so a fresh round reuses index 0 — and an
    /// answer or a phone draft keyed by index alone could land on different questions. An
    /// answer sends it back; the Mac refuses a mismatch (`stale_questions`).
    public var digest: String?

    public init(open: [String]? = nil, answered: [WireExchange] = [],
                round: Int? = nil, structured: [WireStructuredQuestion]? = nil, digest: String? = nil) {
        self.open = open; self.answered = answered; self.round = round; self.structured = structured
        self.digest = digest
    }
}

/// A clarifying question the person answers by choosing. `kind` stays a string (single, multi,
/// toggle, text today) so a kind added later never breaks an old phone's decode.
public struct WireStructuredQuestion: Codable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var kind: String
    public var options: [WireOption]
    public var recommended: [String]
    public var allowOther: Bool

    public init(id: String, text: String, kind: String, options: [WireOption] = [],
                recommended: [String] = [], allowOther: Bool = false) {
        self.id = id; self.text = text; self.kind = kind; self.options = options
        self.recommended = recommended; self.allowOther = allowOther
    }
}

public struct WireOption: Codable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var detail: String?

    public init(id: String, label: String, detail: String? = nil) {
        self.id = id; self.label = label; self.detail = detail
    }
}

/// `selected` holds option ids; a text question's typed answer lives in `other`.
public struct WireStructuredAnswer: Codable, Equatable, Sendable {
    public var questionID: String
    public var selected: [String]
    public var other: String?

    public init(questionID: String, selected: [String] = [], other: String? = nil) {
        self.questionID = questionID; self.selected = selected; self.other = other
    }
}

/// One answered round of questions, index-aligned with its answers.
public struct WireExchange: Codable, Equatable, Sendable {
    public var questions: [String]
    public var answers: [String]

    public init(questions: [String], answers: [String]) {
        self.questions = questions; self.answers = answers
    }
}

/// The preset choice screen: what the Mac recommends and what was chosen.
public struct WireChoice: Codable, Equatable, Sendable {
    public var recommended: String?
    public var reason: String?
    public var chosen: String?
    public var roundsSummary: String?
    /// What each fidelity would seat, in the order the Mac lists them; nil from a Mac that
    /// predates the phone chooser, which the phone reads as "choose on the Mac".
    public var presets: [WirePresetOption]?

    public init(
        recommended: String? = nil, reason: String? = nil, chosen: String? = nil,
        roundsSummary: String? = nil, presets: [WirePresetOption]? = nil
    ) {
        self.recommended = recommended; self.reason = reason; self.chosen = chosen
        self.roundsSummary = roundsSummary; self.presets = presets
    }
}

/// One fidelity on the chooser. `preset` is the `Preset` raw value, kept a string so a fidelity
/// added on the Mac later renders degraded on an older phone. `config` is what the Mac would
/// seat for it right now (`PresetExpansion`); nil for the single-task fidelity, which runs no
/// planning rounds, and for a machine with no agent able to run them.
public struct WirePresetOption: Codable, Equatable, Sendable {
    public var preset: String
    public var config: WireRoundConfig?

    public init(preset: String, config: WireRoundConfig? = nil) {
        self.preset = preset; self.config = config
    }
}

/// An agent, model and effort — the Mac's `ModelChoice`. `agent` is the `AgentID` raw value and
/// `agentName` its display name, so the phone never needs the Mac's agent table.
public struct WireModelChoice: Codable, Equatable, Sendable {
    public var agent: String
    public var agentName: String?
    public var model: String
    public var effort: String
    /// The model's name as the Mac shows it ("Opus 5.5"), so the phone never shows an id. nil from
    /// a Mac that predates it: the phone then falls back to `model`.
    public var modelName: String?
    /// The name of the account or pool this role bills when it holds its own; nil bills the
    /// project's assignment, which the phone does not name.
    public var account: String?
    /// The same account or pool as an opaque key (`AccountChoice.key`), which the phone echoes
    /// back when it edits and never shows. nil bills the project's assignment, and from a Mac
    /// that predates the editor.
    public var accountKey: String?

    public init(agent: String, agentName: String? = nil, model: String, effort: String,
                modelName: String? = nil, account: String? = nil, accountKey: String? = nil) {
        self.agent = agent; self.agentName = agentName; self.model = model; self.effort = effort
        self.modelName = modelName; self.account = account; self.accountKey = accountKey
    }
}

/// One agent in a round configuration — the Mac's `Slot`. `persona` is the `DrafterPersona` raw
/// value for a drafter, synthesizer or reviewer, `fallback` the availability retry.
public struct WireSeat: Codable, Equatable, Sendable {
    public var choice: WireModelChoice
    public var persona: String?
    public var fallback: WireModelChoice?

    public init(choice: WireModelChoice, persona: String? = nil, fallback: WireModelChoice? = nil) {
        self.choice = choice; self.persona = persona; self.fallback = fallback
    }
}

/// The Mac's `RoundConfig` as plain values, for the phone's read-only inspector. `crossCheck` is
/// the `CrossCheckPolicy` raw value and `defaultPlay` the `PlayMode` one. The phone shows an
/// optional agent only when present, so a stage with no agent (Sketch has no polisher) simply
/// has no row.
public struct WireRoundConfig: Codable, Equatable, Sendable {
    public var drafters: [WireSeat]
    public var synthesizer: WireSeat?
    public var reviewer: WireSeat?
    public var crossReviewer: WireSeat?
    public var crossCheck: String?
    public var integrator: WireSeat
    public var encoder: WireSeat
    public var polisher: WireSeat?
    public var refinementCap: Int
    public var polishCap: Int
    public var freshEyesAndDedup: Bool
    public var defaultPlay: String
    public var customized: Bool
    /// The agents a role takes in turn, round after round (the Mac's `RoundConfig.reviewers`,
    /// `integrators`, `polishers`), in order. nil or empty: the role has the one agent above,
    /// which is also the first entry here, so a phone that predates rotations still shows a
    /// sensible agent and ignores these.
    public var reviewers: [WireSeat]?
    public var integrators: [WireSeat]?
    public var polishers: [WireSeat]?

    public init(
        drafters: [WireSeat], synthesizer: WireSeat? = nil, reviewer: WireSeat? = nil,
        crossReviewer: WireSeat? = nil, crossCheck: String? = nil, integrator: WireSeat,
        encoder: WireSeat, polisher: WireSeat? = nil, refinementCap: Int, polishCap: Int,
        freshEyesAndDedup: Bool, defaultPlay: String, customized: Bool,
        reviewers: [WireSeat]? = nil, integrators: [WireSeat]? = nil, polishers: [WireSeat]? = nil
    ) {
        self.drafters = drafters; self.synthesizer = synthesizer; self.reviewer = reviewer
        self.crossReviewer = crossReviewer; self.crossCheck = crossCheck
        self.integrator = integrator; self.encoder = encoder; self.polisher = polisher
        self.refinementCap = refinementCap; self.polishCap = polishCap
        self.freshEyesAndDedup = freshEyesAndDedup; self.defaultPlay = defaultPlay
        self.customized = customized
        self.reviewers = reviewers; self.integrators = integrators; self.polishers = polishers
    }
}

/// How `intake.rounds` and `intake.start` word a refusal that is the Mac's own sentence ("The
/// reviewer already ran, so it can't change."): the `err` code is this prefix and then the
/// sentence, so a phone shows it as it came and an unknown code from a newer Mac still reads.
public enum RoundsRefusal {
    public static let prefix = "refused: "
}

/// How `intake.create` words the refusals of a request that names files outside its project
/// (`named_paths_outside`, and `named_path_denied` / `named_path_unchecked` for paths never shared or
/// not checkable in time). The `err` frame carries the Mac's sentence in `message`: the sentence, then a
/// last line `paths: ["…"]` with the paths as a JSON array (`NamedPaths.pathsLinePrefix`), which is what a
/// client sends back as `allowedNamedPaths`. A connector's ack path keeps only the code, so it carries
/// the message on the code (`carried`) and the phone reads the paths back out of it. IntakeKit cannot
/// import FleetKit: the two sides agree on the line, and a test holds them to it. An older Mac listed
/// the paths as two-space-indented lines instead, which `paths(in:)` still reads.
public enum NamedPathsRefusal {
    public static let code = "named_paths_outside"
    public static let deniedCode = "named_path_denied"
    public static let uncheckedCode = "named_path_unchecked"
    public static let pathsLinePrefix = "paths: "

    private static var codes: [String] { [code, deniedCode, uncheckedCode] }

    public static func carried(code: String, message: String?) -> String {
        guard codes.contains(code), let message else { return code }
        return code + "\n" + message
    }

    /// The paths on the last line of a refusal's `message`, or nil when it has none.
    public static func paths(inMessage message: String) -> [String]? {
        guard let last = message.split(separator: "\n").last, last.hasPrefix(pathsLinePrefix) else { return nil }
        return try? JSONDecoder().decode([String].self, from: Data(last.dropFirst(pathsLinePrefix.count).utf8))
    }

    /// `message` without its paths line: what a person is shown.
    public static func sentence(ofMessage message: String) -> String {
        var lines = message.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last?.hasPrefix(pathsLinePrefix) == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// The paths the Mac listed, when `code` is the outside refusal (carried or bare); nil for any other code.
    public static func paths(in code: String) -> [String]? {
        guard code == Self.code || code.hasPrefix(Self.code + "\n") else { return nil }
        let lines = code.split(separator: "\n").dropFirst()
        if let last = lines.last, last.hasPrefix(pathsLinePrefix),
           let paths = try? JSONDecoder().decode([String].self, from: Data(last.dropFirst(pathsLinePrefix.count).utf8)) {
            return paths
        }
        return lines.filter { $0.hasPrefix("  ") }.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// The Mac's sentence for a carried `named_path_denied` or `named_path_unchecked`, without its paths line;
    /// nil for any other code.
    public static func sentence(in code: String) -> String? {
        guard code.hasPrefix(deniedCode + "\n") || code.hasPrefix(uncheckedCode + "\n") else { return nil }
        var lines = code.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
        if lines.last?.hasPrefix(pathsLinePrefix) == true { lines = lines.dropLast() }
        return lines.joined(separator: "\n")
    }
}

/// One model in an agent's menu, named as the Mac's menus name it. `efforts` are the levels this
/// model takes — empty when it has none, so the phone hides the picker.
public struct WireModelOption: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var efforts: [String]

    public init(id: String, name: String, efforts: [String] = []) {
        self.id = id; self.name = name; self.efforts = efforts
    }
}

/// An account or pool a role could bill instead of the project's assignment. `key` is opaque.
public struct WireAccountOption: Codable, Equatable, Sendable {
    public var key: String
    public var title: String
    public var isPool: Bool

    public init(key: String, title: String, isPool: Bool = false) {
        self.key = key; self.title = title; self.isPool = isPool
    }
}

/// An agent's account picker: the project default's title ("Project default — Work pool") and
/// the choices beside it. The phone shows the picker only when `offersChoice`, or when a role
/// already holds its own account (so it can be put back).
public struct WireAccountMenu: Codable, Equatable, Sendable {
    public var defaultTitle: String
    public var offersChoice: Bool
    public var options: [WireAccountOption]

    public init(defaultTitle: String, offersChoice: Bool, options: [WireAccountOption] = []) {
        self.defaultTitle = defaultTitle; self.offersChoice = offersChoice; self.options = options
    }
}

/// One agent in the inspector's model menu. `reason` is why it cannot be picked ("Grok: run
/// `grok login`"); nil means it can. `efforts` are the levels any model of this agent takes
/// unless the model's own option says otherwise (a model typed in by hand has no option), and
/// `planningEffort` the level a fresh role starts at. `accountModels` holds the lists of
/// accounts and pools whose models differ from `models`, by `WireAccountOption.key`.
/// `defaultChoice` is what a role newly given to this agent starts as.
public struct WireAgentOption: Codable, Equatable, Sendable {
    public var agent: String
    public var name: String
    public var reason: String?
    public var models: [WireModelOption]
    public var accountModels: [String: [WireModelOption]]?
    public var efforts: [String]
    public var planningEffort: String
    public var defaultChoice: WireModelChoice?
    public var accounts: WireAccountMenu?

    public init(agent: String, name: String, reason: String? = nil, models: [WireModelOption] = [],
                accountModels: [String: [WireModelOption]]? = nil, efforts: [String] = [],
                planningEffort: String = "", defaultChoice: WireModelChoice? = nil,
                accounts: WireAccountMenu? = nil) {
        self.agent = agent; self.name = name; self.reason = reason; self.models = models
        self.accountModels = accountModels; self.efforts = efforts; self.planningEffort = planningEffort
        self.defaultChoice = defaultChoice; self.accounts = accounts
    }
}

/// Everything the phone builds the Rounds editor's menus from, in the order the Mac lists agents.
public struct WireRoundsMenu: Codable, Equatable, Sendable {
    public var agents: [WireAgentOption]

    public init(agents: [WireAgentOption]) { self.agents = agents }
}

/// What a shaping intake's tape has already run (the Mac's `ShapingEdit`), so the phone shows
/// those roles locked and sets the caps the way the Mac does. `locked` names roles by the ids the
/// phone's inspector uses ("drafter0", "synthesizer", "reviewer", "crossReviewer", "integrator",
/// "encoder", "polisher"). The caps are shown as cap plus the tape's extend/trim counter, the
/// rounds the stage will actually run. `editable` is false while a round runs, with `reason`
/// saying so; the Mac refuses an edit then.
public struct WireRoundsLock: Codable, Equatable, Sendable {
    public var editable: Bool
    public var reason: String?
    public var locked: [String]
    public var refineDone: Bool
    public var polishDone: Bool
    public var freshEyesDone: Bool
    public var extraRefinement: Int
    public var extraPolish: Int
    public var refinementFloor: Int
    public var polishFloor: Int

    public init(editable: Bool, reason: String? = nil, locked: [String] = [], refineDone: Bool = false,
                polishDone: Bool = false, freshEyesDone: Bool = false, extraRefinement: Int = 0,
                extraPolish: Int = 0, refinementFloor: Int = 0, polishFloor: Int = 0) {
        self.editable = editable; self.reason = reason; self.locked = locked
        self.refineDone = refineDone; self.polishDone = polishDone; self.freshEyesDone = freshEyesDone
        self.extraRefinement = extraRefinement; self.extraPolish = extraPolish
        self.refinementFloor = refinementFloor; self.polishFloor = polishFloor
    }
}

/// Why an intake failed, with the tail of the agent's output when there is one.
public struct WireFailure: Codable, Equatable, Sendable {
    public var reason: String
    public var output: String?

    public init(reason: String, output: String? = nil) {
        self.reason = reason; self.output = output
    }
}

/// The plan document at one checkpoint. `added`/`removed` are a block-level diff against the
/// parent checkpoint, nil when not asked for.
public struct WireIntakePlan: Codable, Equatable, Sendable {
    public var checkpoint: Int
    public var roundName: String
    public var editsVersion: String
    public var markdown: String
    public var outline: [WireSection]
    public var notes: [WireNote]
    public var added: [Int]?
    public var removed: [WireRemovedBlock]?
    /// The intake's ask threads, for the reader's cards and index; their turns are fetched on
    /// demand (`intake.thread.get`). nil from a Mac without threads.
    public var threads: [WireThreadSummary]?
    /// Every thread's diffs still awaiting the human, in full, for the reader's gutter. nil from
    /// a Mac without threads.
    public var pendingDiffs: [WirePendingDiff]?
    /// The plan's visual blocks, so the reader lays them out before their bytes arrive. nil from
    /// a Mac without visuals.
    public var visuals: [WireVisualRef]?
    /// The tasks citing each entry of the plan's `fd-arch` blocks: entry key to the tasks' shown ids
    /// (`T-4`), for the chips the reader draws (they select nothing on the phone). nil from a Mac
    /// that predates the architecture view, and when no task cites an entry.
    public var archTasks: [String: [String]]?

    public init(
        checkpoint: Int, roundName: String, editsVersion: String, markdown: String,
        outline: [WireSection] = [], notes: [WireNote] = [], added: [Int]? = nil,
        removed: [WireRemovedBlock]? = nil, threads: [WireThreadSummary]? = nil,
        pendingDiffs: [WirePendingDiff]? = nil, visuals: [WireVisualRef]? = nil,
        archTasks: [String: [String]]? = nil
    ) {
        self.checkpoint = checkpoint; self.roundName = roundName; self.editsVersion = editsVersion
        self.markdown = markdown; self.outline = outline; self.notes = notes
        self.added = added; self.removed = removed
        self.threads = threads; self.pendingDiffs = pendingDiffs
        self.visuals = visuals
        self.archTasks = archTasks
    }
}

/// One heading in the plan's outline, with per-round churn and whether it is still moving.
public struct WireSection: Codable, Equatable, Sendable {
    public var heading: String
    public var level: Int
    public var blockIndex: Int
    public var churn: [Int]
    public var diverging: Bool
    public var settledSince: String?

    public init(
        heading: String, level: Int, blockIndex: Int, churn: [Int] = [], diverging: Bool = false,
        settledSince: String? = nil
    ) {
        self.heading = heading; self.level = level; self.blockIndex = blockIndex
        self.churn = churn; self.diverging = diverging; self.settledSince = settledSince
    }
}

/// A block present in the parent checkpoint but gone now; `after` is the block it followed.
public struct WireRemovedBlock: Codable, Equatable, Sendable {
    public var after: Int?
    public var text: String

    public init(after: Int? = nil, text: String) {
        self.after = after; self.text = text
    }
}

/// One archived intake, as `FleetRequest.intakeArchived` lists it: enough to pick the id for
/// `intake.unarchive`. Archived intakes are not in the snapshot (the list is the active ones).
public struct WireArchivedIntake: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    /// `IntakeTitle.lead`, as in `WireIntakeSummary`.
    public var title: String
    /// `IntakeState` raw value.
    public var state: String
    /// When the intake was archived: the archive marker's modification date. nil if unreadable.
    public var archivedAt: Date?

    public init(id: UUID, title: String, state: String, archivedAt: Date?) {
        self.id = id; self.title = title; self.state = state; self.archivedAt = archivedAt
    }
}
