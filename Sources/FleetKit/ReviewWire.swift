import Foundation

/// The reply to `FleetRequest.intakeReview`: everything the phone's Review and Release section
/// draws, worked out on the Mac from the same models its review bar reads (`ReviewBarModel`,
/// `TaskSet`, `ReleaseSummary`). **The phone counts, gates and words nothing itself** — a count
/// or a "why not" derived twice is how the release sheet once read "Release 7 Tasks" over
/// "2 tasks". Strings, not enums, so a newer Mac's values degrade on an older phone instead of
/// throwing and ending its socket.
public struct WireReleaseReview: Codable, Equatable, Sendable {
    /// `IntakeState` raw value when this was read: `review`, or `releasing` / `released` /
    /// `partiallyReleased` with `result` set once there is one. `releasing` has no `tasks`; a
    /// released plan's are read-only and carry their live status (an older Mac sent none).
    public var state: String
    /// What release will write, counted: "3 new tasks · 2 edits · 1 dependency".
    public var summary: String
    /// "2 dropped"; nil while nothing is left out.
    public var droppedLine: String?
    /// The full release gate (`ReviewBarModel.canRelease`: undecided drift, nothing to write, an
    /// export that would refuse) and, when false, why.
    public var canRelease: Bool
    public var releaseHelp: String?
    /// The button's words: "Release 3 New Tasks", "Release Changes".
    public var releaseButton: String
    /// The confirmation alert's sentence: "Writes 3 new tasks · 2 notices (1 session message)."
    public var confirmation: String
    /// Why release would refuse to export the plan (`ReleaseReview.exportRefusal`).
    public var exportRefusal: String?
    /// What validation dropped from the change set; release goes ahead without it.
    public var visualWarnings: [String]
    /// False for a single task: it has no planning rounds to send it back to.
    public var canSendBack: Bool
    public var tasks: [WireReviewTask]
    /// Once release has started or finished.
    public var result: WireReleaseResult?
    /// Tasks the plan does not touch but an edge names (an existing task a new one waits on): no
    /// op, nothing to decide, but the phone's wave map needs them as endpoints for its lines.
    /// nil from a Mac that predates the map.
    public var contextTasks: [WireContextTask]?
    /// Released only: where the released tasks stand, as the Mac's released bar words its gauge
    /// ("Released: 3 ready · 1 in progress · 2 done"). nil until the Mac has read the live graph,
    /// and from a Mac that predates live tasks on the phone.
    public var progress: String?
    /// The plan's project ETA: the review's own simulation in review, the swarm's live one once
    /// released (nil until it has one). nil from a Mac that predates task ETAs.
    public var projectETA: WireProjectETA?
    /// Each wave's span in minutes, over the waves the simulation ran. nil as `projectETA`.
    public var waveSpans: [WireWaveSpan]?
    /// Released only: `executing`, `blocked` or `completed`, as `WireIntakeSummary.execution`. nil from
    /// a Mac that predates it.
    public var execution: String?
    /// As `WireIntakeSummary.landingNeedsYou`.
    public var landingNeedsYou: Bool?

    public init(
        state: String, summary: String, droppedLine: String? = nil, canRelease: Bool, releaseHelp: String? = nil,
        releaseButton: String, confirmation: String, exportRefusal: String? = nil, visualWarnings: [String] = [],
        canSendBack: Bool = true, tasks: [WireReviewTask] = [], result: WireReleaseResult? = nil,
        contextTasks: [WireContextTask]? = nil, progress: String? = nil,
        projectETA: WireProjectETA? = nil, waveSpans: [WireWaveSpan]? = nil, execution: String? = nil,
        landingNeedsYou: Bool? = nil
    ) {
        self.state = state; self.summary = summary; self.droppedLine = droppedLine
        self.canRelease = canRelease; self.releaseHelp = releaseHelp; self.releaseButton = releaseButton
        self.confirmation = confirmation; self.exportRefusal = exportRefusal
        self.visualWarnings = visualWarnings; self.canSendBack = canSendBack; self.tasks = tasks
        self.result = result; self.contextTasks = contextTasks; self.progress = progress
        self.projectETA = projectETA; self.waveSpans = waveSpans; self.execution = execution
        self.landingNeedsYou = landingNeedsYou
    }
}

/// How long the plan takes (`ETAResult`), in whole minutes: the makespan at `cap` agents, the
/// critical path no cap can beat, and what the number leans on. The phone words them; the optional
/// tail is the released swarm's.
public struct WireProjectETA: Codable, Equatable, Sendable {
    public var minutes: Int
    /// The longest chain of time left, as if the cap were unlimited.
    public var floorMinutes: Int
    public var cap: Int
    /// Tasks whose time is a median stand-in.
    public var unestimated: Int
    /// Open tasks outside the plan with no estimate, counted as finishing now.
    public var waitingOutside: Int
    /// Released only: when it lands (from when the Mac built it); nil while paused.
    public var etaAt: Date?
    public var paused: Bool?
    /// Released only: the planned wave in progress and the wave count, 1-based, as a person counts.
    public var currentWave: Int?
    public var waveCount: Int?
    /// Released only: the wave after which the last re-estimate was applied (1-based), and whether one is running.
    public var reestimatedAfterWave: Int?
    public var reestimating: Bool?

    public init(minutes: Int, floorMinutes: Int, cap: Int, unestimated: Int, waitingOutside: Int, etaAt: Date? = nil,
                paused: Bool? = nil, currentWave: Int? = nil, waveCount: Int? = nil,
                reestimatedAfterWave: Int? = nil, reestimating: Bool? = nil) {
        self.minutes = minutes; self.floorMinutes = floorMinutes; self.cap = cap; self.unestimated = unestimated
        self.waitingOutside = waitingOutside; self.etaAt = etaAt; self.paused = paused
        self.currentWave = currentWave; self.waveCount = waveCount
        self.reestimatedAfterWave = reestimatedAfterWave; self.reestimating = reestimating
    }
}

/// One wave's span: its last finish minus its first start. `wave` is 0-based, as `WireReviewTask.wave`.
public struct WireWaveSpan: Codable, Equatable, Sendable {
    public var wave: Int
    public var minutes: Int

    public init(wave: Int, minutes: Int) { self.wave = wave; self.minutes = minutes }
}

/// One task the review shows. `op` is the op's STABLE index (the base change set's op `i` keeps
/// `i` for the whole review; an op added in review is numbered after them), which is what
/// `FleetCommand.intakeReviewOp` addresses; `id` is the node id (`new:<tempId>` for a task the
/// plan creates, the task's own id for an existing one) that `intakeSendBack` addresses.
public struct WireReviewTask: Codable, Equatable, Sendable, Identifiable {
    public var op: Int
    public var id: String
    public var title: String
    /// "new" | "followUp" | "edit" | "reopen" | "existing".
    public var origin: String
    public var type: String?
    public var priority: Int?
    public var labels: [String]
    public var description: String?
    public var acceptance: String?
    public var isDropped: Bool
    /// The op whose Undo brings this dropped row back: the drop that took it, which may be the
    /// task it hung off. nil unless dropped.
    public var undoOp: Int?
    /// How many OTHER ops dropping this task takes with it (its edges and follow-ups); 0 for none.
    public var alsoDrops: Int
    /// nil while the task holds.
    public var drift: WireTaskDrift?
    /// A Revise round changed this task.
    public var revised: Bool
    /// Edited on the Mac in review.
    public var reviewEdited: Bool
    /// An existing task made to wait on a new one: written only once release makes the new task.
    public var waitsForRelease: Bool
    public var dependsOn: [String]
    public var neededBy: [String]
    /// The id a person should see (`TaskItemStyle.shownID` on the Mac): the released id, an
    /// existing task's id, or nil for a task not yet created. Never the raw `new:` temp id, which
    /// `id` still carries for addressing. Optional so a review from an older Mac decodes.
    public var shownID: String?
    /// 0-based: the longest `blocks` path to the task (`TaskSet.Node.wave`); 0 can start now. A
    /// dropped task is placed where its dropped edges would have put it. nil from an older Mac,
    /// which the phone reads as "no wave map".
    public var wave: Int?
    /// The node ids behind `dependsOn` / `neededBy`, in the same order, so the map can draw a line
    /// to a task rather than to a title two tasks may share. nil from an older Mac.
    public var dependsOnIDs: [String]?
    public var neededByIDs: [String]?
    /// `TaskSet.Status` raw value: `ready`, `blocked`, `inProgress`, `done`, `deferred`,
    /// `notReleased`. A string so a newer Mac's status degrades instead of throwing.
    public var status: String?
    /// Released only: who holds the task in the live graph (its assignee); nil while nobody does.
    public var holder: String?
    /// Released only: the task's swarm agent said BLOCKED: and waits on a person. Drawn as
    /// Blocked over `status`, which still says what the graph says. nil while it is not, and from
    /// an older Mac.
    public var blocker: WireTaskBlocker?
    /// The task's estimate in minutes; nil with none (or for a dropped task, and from a Mac that
    /// predates task ETAs). The phone words it ("~25m").
    public var estimateMinutes: Int?
    /// The estimate is a median stand-in ("~?"); nil when it is the task's own.
    public var estimateIsFallback: Bool?
    /// Released only: whole minutes a task in progress has run (floored).
    public var elapsedMinutes: Int?
    /// Released only: whole minutes a finished task took (rounded).
    public var actualMinutes: Int?
    /// Released only: a task in progress has run past its estimate.
    public var overrun: Bool?

    public init(
        op: Int, id: String, title: String, origin: String, type: String? = nil, priority: Int? = nil,
        labels: [String] = [], description: String? = nil, acceptance: String? = nil, isDropped: Bool = false,
        undoOp: Int? = nil, alsoDrops: Int = 0, drift: WireTaskDrift? = nil, revised: Bool = false,
        reviewEdited: Bool = false, waitsForRelease: Bool = false, dependsOn: [String] = [], neededBy: [String] = [],
        shownID: String? = nil, wave: Int? = nil, dependsOnIDs: [String]? = nil, neededByIDs: [String]? = nil,
        status: String? = nil, holder: String? = nil, blocker: WireTaskBlocker? = nil,
        estimateMinutes: Int? = nil, estimateIsFallback: Bool? = nil, elapsedMinutes: Int? = nil,
        actualMinutes: Int? = nil, overrun: Bool? = nil
    ) {
        self.op = op; self.id = id; self.title = title; self.origin = origin; self.type = type
        self.priority = priority; self.labels = labels; self.description = description
        self.acceptance = acceptance; self.isDropped = isDropped; self.undoOp = undoOp
        self.alsoDrops = alsoDrops; self.drift = drift; self.revised = revised
        self.reviewEdited = reviewEdited; self.waitsForRelease = waitsForRelease
        self.dependsOn = dependsOn; self.neededBy = neededBy; self.shownID = shownID
        self.wave = wave; self.dependsOnIDs = dependsOnIDs; self.neededByIDs = neededByIDs; self.status = status
        self.holder = holder; self.blocker = blocker
        self.estimateMinutes = estimateMinutes; self.estimateIsFallback = estimateIsFallback
        self.elapsedMinutes = elapsedMinutes; self.actualMinutes = actualMinutes; self.overrun = overrun
    }
}

/// What a blocked swarm agent asked of a person (the Mac's `TaskBlocker`): who, what it said after
/// `BLOCKED:`, and the fields it wants answered. The phone answers it with `intake.blockerReply`;
/// the Mac words the reply (`BlockerReply`), so the phone only collects answers.
public struct WireTaskBlocker: Codable, Equatable, Sendable {
    /// Which block this is (the agent's session and what it said, hashed): sent back with the
    /// reply so an answer to a block that has since changed is refused, not typed into a tab
    /// asking something else.
    public var key: String
    public var agentName: String
    public var summary: String
    /// When the block was seen; nil when the Mac does not know.
    public var since: Date?
    /// nil when the agent asked in words only: the phone offers a free-text reply.
    public var fields: [WireBlockerField]?

    public init(key: String, agentName: String, summary: String, since: Date? = nil, fields: [WireBlockerField]? = nil) {
        self.key = key; self.agentName = agentName; self.summary = summary; self.since = since; self.fields = fields
    }
}

/// One question of a blocker's form (`BlockerField`).
public struct WireBlockerField: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var label: String
    /// "choice" (one of `options`) | "multi" (any of them) | "check" (one box) | "text" |
    /// "longText". A string so a newer kind degrades to a text field instead of throwing.
    public var kind: String
    public var options: [String]

    public init(id: String, label: String, kind: String, options: [String] = []) {
        self.id = id; self.label = label; self.kind = kind; self.options = options
    }
}

/// A task only an edge of the plan names (`TaskSet.Origin.existing`): read-only context the wave
/// map draws faded, so a line from a new task to the existing one it waits on has an end.
public struct WireContextTask: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    /// The id a person should see (`TaskItemStyle.shownID`).
    public var shownID: String?
    public var wave: Int
    /// As `WireReviewTask.status`.
    public var status: String
    public var dependsOnIDs: [String]
    public var neededByIDs: [String]

    public init(id: String, title: String, shownID: String? = nil, wave: Int, status: String,
                dependsOnIDs: [String] = [], neededByIDs: [String] = []) {
        self.id = id; self.title = title; self.shownID = shownID; self.wave = wave; self.status = status
        self.dependsOnIDs = dependsOnIDs; self.neededByIDs = neededByIDs
    }
}

/// How the graph moved under one task since triage.
public struct WireTaskDrift: Codable, Equatable, Sendable {
    /// "drifted" (confirm or drop it) | "impossible" (the task is gone; release skips it).
    public var kind: String
    public var reason: String
    /// The person already confirmed a drifted task.
    public var confirmed: Bool

    public init(kind: String, reason: String, confirmed: Bool = false) {
        self.kind = kind; self.reason = reason; self.confirmed = confirmed
    }
}

/// What release did, or is doing: `releasing` carries no counts yet.
public struct WireReleaseResult: Codable, Equatable, Sendable {
    /// How many tasks were written; nil while still releasing.
    public var taskCount: Int?
    /// Why a partial release stopped.
    public var error: String?
    /// Delivery notices that went missing; the tasks were written regardless.
    public var warnings: [String]

    public init(taskCount: Int? = nil, error: String? = nil, warnings: [String] = []) {
        self.taskCount = taskCount; self.error = error; self.warnings = warnings
    }
}
