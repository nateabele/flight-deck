import Foundation

/// One swarm's lifecycle. `paused`, `idle` and `draining` all stop new claims; `draining`
/// additionally becomes `stopped` when the last working agent goes idle. `idle` is a swarm that
/// has nothing to claim for now and holds its identity until work arrives.
/// A relaunch changes none of these (`SwarmStore.restore`).
public enum SwarmState: String, Codable, Sendable, Equatable { case running, paused, draining, idle, stopped }

/// Why a swarm stopped: the user stopped it, its work ran out, or Turn Off ended it.
public enum SwarmStopCause: String, Codable, Sendable { case byHand, finished, turnedOff }

/// Where a swarm's agents work. Encoded as `{"main":true}` or `{"branch":"fc/…","worktree":"/…"}`;
/// any other shape is refused.
public enum SwarmLane: Equatable, Sendable {
    case main
    case branch(name: String, worktree: String)
}

extension SwarmLane: Codable {
    private enum Keys: String, CodingKey { case main, branch, worktree }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if try c.decodeIfPresent(Bool.self, forKey: .main) == true {
            self = .main
        } else if let name = try c.decodeIfPresent(String.self, forKey: .branch),
                  let worktree = try c.decodeIfPresent(String.self, forKey: .worktree) {
            self = .branch(name: name, worktree: worktree)
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "lane is neither main nor a branch with a worktree"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .main: try c.encode(true, forKey: .main)
        case .branch(let name, let worktree):
            try c.encode(name, forKey: .branch)
            try c.encode(worktree, forKey: .worktree)
        }
    }
}

/// Why a swarm that could otherwise work starts nothing for now. It claims nothing, does not finish or
/// park, and its tasks are not Unstaffed. Agents that are at work go on.
public struct SwarmHold: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Its worktree is being made.
        case preparing
        case landing

        /// One that a newer build wrote reads as `preparing`: that checks the worktree, then lets go.
        public init(from decoder: Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .preparing
        }
    }
    public var kind: Kind
    /// As a person reads it: "making its branch", "landing wave 2".
    public var reason: String
    public init(kind: Kind, reason: String) { self.kind = kind; self.reason = reason }

    public static let preparing = SwarmHold(kind: .preparing, reason: "making its branch")
    /// Set by the swarm itself when only landing is left. It lifts this one itself too, when there is
    /// work again or nothing left to land; any other landing hold is the landing's own.
    public static let lastWave = SwarmHold(kind: .landing, reason: "landing its last wave")
}

/// A swarm's identity: at most one live swarm per key. `intake` is nil for an all-ready swarm.
public struct SwarmKey: Hashable, Sendable {
    public let project: String
    public let intake: UUID?
    public init(project: String, intake: UUID?) { self.project = project; self.intake = intake }
}

/// `done` is an agent that has left the swarm for good (its tab closed, or the swarm stopped);
/// `handedOff` is one whose work moved to a fresh agent (L3-U).
public enum SwarmAgentState: String, Codable, Sendable, Equatable { case starting, working, idle, handedOff, done }

/// Which ready tasks a swarm may claim. An intake swarm carries the task ids its release
/// created, resolved once at launch, so the controller never needs the intake store to tick.
public enum SwarmFilter: Equatable, Sendable {
    case intake(id: UUID, tasks: [String])
    case allReady

    public func admits(_ task: String) -> Bool {
        switch self {
        case .allReady: true
        case .intake(_, let tasks): tasks.contains(task)
        }
    }
}

extension SwarmFilter {
    public var intakeID: UUID? {
        if case .intake(let id, _) = self { id } else { nil }
    }
    public var intakeTasks: [String]? {
        if case .intake(_, let tasks) = self { tasks } else { nil }
    }
}

extension SwarmFilter: Codable {
    private enum Keys: String, CodingKey { case intake, tasks, allReady }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if let id = try c.decodeIfPresent(UUID.self, forKey: .intake) {
            self = .intake(id: id, tasks: try c.decodeIfPresent([String].self, forKey: .tasks) ?? [])
        } else if try c.decodeIfPresent(Bool.self, forKey: .allReady) == true {
            self = .allReady
        } else {
            // Refused rather than defaulted to `allReady`: a filter that lost its intake and
            // silently widened to the whole project would claim work nobody released.
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "filter names neither an intake nor allReady"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .intake(let id, let tasks):
            try c.encode(id, forKey: .intake)
            try c.encode(tasks, forKey: .tasks)
        case .allReady:
            try c.encode(true, forKey: .allReady)
        }
    }
}

/// `harness|model|knobs|pool`. Two agents with equal keys are interchangeable for reuse (spec §2).
/// Knobs are sorted so a block written `{effort, agent}` and one written `{agent, effort}` are the
/// same configuration — a map's iteration order must never decide whether an agent is reused.
public struct ConfigKey: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ block: ExecutionBlock) {
        rawValue = [block.agent.rawValue, block.model, Self.knobsText(block.knobs), block.pool.rawValue].joined(separator: "|")
    }
    /// `k=v` pairs sorted by key and joined with `,`: the one spelling of a knob set that the key,
    /// the launch sheet and the swarm panel share.
    public static func knobsText(_ knobs: [String: String]) -> String {
        knobs.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    }
    public var description: String { rawValue }
}

/// An execution block persisted through the same codec br's `agent_context` uses, so a stored
/// block and a task's block can never disagree about a field.
public struct StoredBlock: Codable, Equatable, Sendable {
    public var block: ExecutionBlock
    public init(_ block: ExecutionBlock) { self.block = block }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        switch ExecutionBlockCodec.decode(agentContext: text) {
        case .success(let block?): self.block = block
        case .success(nil):
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "no execution block"))
        case .failure(let error):
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: error.message))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(try ExecutionBlockCodec.encode(block, into: nil))
    }
}

/// `AccountLease` is not `Codable` in the contract; this is its persisted shape.
public struct StoredLease: Codable, Equatable, Sendable {
    public var id: UUID
    public var pool: PoolID
    public var account: AccountRef
    public init(_ lease: AccountLease) { id = lease.id; pool = lease.pool; account = lease.account }
    public var lease: AccountLease { AccountLease(id: id, pool: pool, account: account) }
}

public struct SwarmAgentRecord: Codable, Equatable, Sendable {
    public var session: UUID
    public var agentName: String
    public var config: ConfigKey
    public var block: StoredBlock
    public var lease: StoredLease?
    public var task: String?
    public var state: SwarmAgentState
    /// Written and saved BEFORE `br update --claim` runs, cleared once its outcome is recorded.
    /// A crash between the claim landing and the record being saved leaves this set, which is
    /// how a restore finds out whether to adopt the claim (Review Focus: crash mid-claim).
    public var pendingClaim: String?
    /// Set when this agent must never be reused again: its context was not reset, or it never
    /// showed a composer (spec §10).
    public var excludedFromReuse: Bool
    /// True for an agent the swarm opened and has not typed a prompt at, whose context is therefore
    /// clean. Nil, which is also what an older app saved, counts as prompted.
    public var neverPrompted: Bool?
    /// What an agent whose task was taken back has not been told yet. Its tab may be frozen, and is
    /// never woken for this.
    public var owedNotice: String?
    /// The conversation that notice is for, and how often it was tried.
    public var noticeConversation: UUID?
    public var noticeTries: Int?
    /// A short human note for the row: "stuck at start", "reset failed", "replaced", "tab closed".
    public var marker: String?
    /// The last task this agent closed — what the row's *done* marker names.
    public var lastTask: String?
    public var stateSince: Date
    public var handedOffFrom: UUID?
    public var handedOffTo: UUID?
    /// The agent was seen starting a turn on `task`. Until then its prompt was typed, which is not
    /// proof that it arrived. Nil also in a record saved before this was watched.
    public var turnSeen: Bool? = nil
    /// The agent said BLOCKED: and waits on a person. It keeps its task, and fills no slot.
    public var waitsOnPerson: Bool? = nil
    /// When the agent's tab was opened; nil once the agent is reused, so an agent that has it is on
    /// its first launch.
    public var freshSince: Date? = nil
    /// The conversations it has had in a branch lane, so that one opened again later goes back there. Nil
    /// for an agent of the main checkout.
    public var conversations: [UUID]? = nil
    /// The agent said WAITING: and waits for other work. Like `waitsOnPerson`, it fills no slot.
    public var waitsOnWork: Bool? = nil
    /// What it waits to see finished, since it last stopped (`BlockedAgentWaker`).
    public var workWait: WorkWait? = nil

    /// It stopped, for a person or for other work.
    public var isStopped: Bool { waitsOnPerson == true || waitsOnWork == true }
    /// A blocked agent may wait for days; the swarm goes on without its slot meanwhile.
    public var fillsSlot: Bool { state == .starting || (state == .working && !isStopped) }

    public init(session: UUID, agentName: String, block: ExecutionBlock, lease: AccountLease?,
                task: String?, state: SwarmAgentState, stateSince: Date) {
        self.session = session; self.agentName = agentName
        self.config = ConfigKey(block); self.block = StoredBlock(block)
        self.lease = lease.map(StoredLease.init); self.task = task; self.state = state
        self.pendingClaim = nil; self.excludedFromReuse = false; self.marker = nil
        self.lastTask = nil; self.stateSince = stateSince
        self.handedOffFrom = nil; self.handedOffTo = nil
    }

    /// The `marker` of an agent whose task Flight Deck took back because it was silent or had ended.
    public static let returnedMarker = "task returned"
    /// Such an agent: it left the swarm, and its tab may still be open.
    public var wasReturned: Bool { state == .done && marker == Self.returnedMarker }
    public mutating func dropNotice() { owedNotice = nil; noticeConversation = nil; noticeTries = nil }
}

public struct WaitingTask: Codable, Equatable, Sendable {
    public var task: String
    public var reason: String
    public init(task: String, reason: String) { self.task = task; self.reason = reason }
}

/// A ready task the swarm could not claim, and when it tries again.
public struct ClaimFailure: Codable, Equatable, Sendable {
    /// The first wait, and the longest; each failure doubles it.
    public static let firstWait: TimeInterval = 60, longestWait: TimeInterval = 600

    public var reason: String
    /// The task as `br ready` listed it (`ReadyTask.revision`). Once that differs, it is tried at once.
    public var revision: String?
    public var wait: TimeInterval
    public var until: Date

    public init(reason: String, revision: String?, wait: TimeInterval, until: Date) {
        self.reason = reason; self.revision = revision; self.wait = wait; self.until = until
    }
}

/// How often one task was taken back from an agent of the swarm. A task that two agents lost waits for a
/// person: a third would most likely go the same way, and each opens a tab.
public struct TaskReturns: Codable, Equatable, Sendable {
    public static let limit = 2
    public static let reason = "on hold: two agents lost it. Change the task, or pause and resume the swarm, to try again"

    public var count: Int
    /// The task as br had it once that was over (`ReadyTask.revision`); nil until that was read. Once it
    /// differs, someone changed the task.
    public var revision: String?
    public var isHeld: Bool { count >= Self.limit }

    public init(count: Int, revision: String? = nil) { self.count = count; self.revision = revision }
}

/// A swarm that paused itself over failing launches, and when it tries again.
public struct LaunchRetry: Codable, Equatable, Sendable {
    /// The config (`ConfigKey`) that failed; empty when that is not known. One of its agents
    /// starting work ends the trial.
    public var config: String
    /// How many times in a row the swarm has paused itself, which sets how long it waits.
    public var pauses: Int
    /// While paused, when it tries again; while running, when this trial began.
    public var at: Date
    public init(config: String, pauses: Int, at: Date) { self.config = config; self.pauses = pauses; self.at = at }
}

/// At most one live swarm per `key` (project and intake).
public struct SwarmRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    /// The standardized project path (`FlywheelObserveService.key`).
    public var project: String
    public var cap: Int
    /// Pool id → its own cap. A dictionary keyed by `String` rather than `PoolID` so it encodes
    /// as a JSON object: `JSONEncoder` writes a non-`String`-keyed dictionary as an array.
    public var poolCaps: [String: Int]
    public var filter: SwarmFilter
    public var state: SwarmState
    public var agents: [SwarmAgentRecord]
    public var createdAt: Date
    /// The header banner: the restart notice, or why the swarm paused itself.
    public var banner: String?
    /// Tasks the last fill could not start, with why (spec §4 step 3).
    public var waiting: [WaitingTask]
    /// Ready tasks whose block cannot be routed (spec §10). Kept apart from `waiting` because
    /// they never count against auto-stop: a swarm whose only ready work is unroutable is done.
    public var unroutable: [WaitingTask]
    /// Config key → consecutive spawn failures (spec §10: three in a row pause the swarm).
    public var spawnFailures: [String: Int]
    /// The scheduler-ordered ready task ids the last fill saw, before the filter: the order the
    /// project's tasks are expected to start in.
    public var ranking: [String] = []
    /// `cap` was left on auto (`SwarmAutoCap`): it holds the resolved number, which the controller
    /// reads as any other, and a release that widens the swarm raises it. A cap set by hand is not.
    public var autoCap: Bool = false
    /// Where this swarm's agents work. Chosen at launch, and never changed.
    public var lane: SwarmLane = .main
    /// A branch lane's number, from 1 (`LaneRef.index`).
    public var laneIndex: Int? = nil
    /// Why a swarm that started beside another one shares the main checkout with it.
    public var laneNote: String? = nil
    /// False until the lane's worktree was made, and again once the lane was removed. In between agents may
    /// have worked on its branch, so it is kept, also when somebody deletes its folder. Read it through
    /// `isLaneMade`: an older build keeps `lane` and drops this, and a lane it saved must not read as removed.
    public var laneMade: Bool? = nil
    /// Why the lane was not removed after its work landed.
    public var keptBecause: String? = nil
    /// The run of the lane's setup command (`GateRunner`), which goes on while the app restarts.
    public var setupRun: UUID? = nil
    public var hold: SwarmHold? = nil
    /// The titles of the tasks or gates this swarm's intake is parked behind (the reconciler's
    /// `ReconcilePlanner` writes titles, not ids); empty when it waits on nothing.
    public var waitingOn: [String] = []
    /// Task → why it could not be claimed, while it is still ready.
    public var claimFailures: [String: ClaimFailure] = [:]
    /// Task → how often it was taken back from an agent here. A relaunch starts with none, and a person's
    /// Resume lifts what is on hold.
    public var returns: [String: TaskReturns] = [:]
    /// Why the swarm last stopped; nil while it has not.
    public var stopCause: SwarmStopCause? = nil
    /// Set while the swarm waits to try launching again after it paused itself, and while it tries;
    /// nil once a launch works, or a person pauses or resumes it.
    public var launchRetry: LaunchRetry? = nil
    public var intake: UUID? { filter.intakeID }
    public var key: SwarmKey { SwarmKey(project: project, intake: intake) }
    /// Its branch and worktree; nil in the main checkout.
    public var laneRef: LaneRef? {
        guard case .branch(let name, let worktree) = lane else { return nil }
        return LaneRef(branch: name, worktree: worktree, index: laneIndex ?? 1)
    }
    /// The folder its agents work in.
    public var checkout: String { laneRef?.worktree ?? project }
    /// The lane was made and not removed.
    public var isLaneMade: Bool { laneRef != nil && laneMade != false }
    /// Its branch may have work that is only there: it is at work, or was never removed.
    public var keepsLane: Bool { laneRef != nil && (state != .stopped || isLaneMade) }
    /// Its worktree is there to work in, as far as the swarm knows.
    public var hasWorktree: Bool { isLaneMade && hold?.kind != .preparing }
    /// The tasks on hold.
    public var held: Set<String> { Set(returns.filter { $0.value.isHeld }.keys) }

    public init(id: UUID, project: String, cap: Int, poolCaps: [String: Int], filter: SwarmFilter,
                state: SwarmState, agents: [SwarmAgentRecord], createdAt: Date, autoCap: Bool = false) {
        self.id = id; self.project = project; self.cap = cap; self.poolCaps = poolCaps
        self.filter = filter; self.state = state; self.agents = agents; self.createdAt = createdAt
        self.autoCap = autoCap
        self.banner = nil; self.waiting = []; self.unroutable = []; self.spawnFailures = [:]
    }

    /// A record saved before `ranking` existed has none. Hand-written so an older `swarms.json`
    /// still decodes: every new stored field must be decoded here too (with `decodeIfPresent` and a
    /// default), or it is silently dropped on every load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        project = try c.decode(String.self, forKey: .project)
        cap = try c.decode(Int.self, forKey: .cap)
        poolCaps = try c.decode([String: Int].self, forKey: .poolCaps)
        filter = try c.decode(SwarmFilter.self, forKey: .filter)
        state = try c.decode(SwarmState.self, forKey: .state)
        agents = try c.decode([SwarmAgentRecord].self, forKey: .agents)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        banner = try c.decodeIfPresent(String.self, forKey: .banner)
        waiting = try c.decode([WaitingTask].self, forKey: .waiting)
        unroutable = try c.decode([WaitingTask].self, forKey: .unroutable)
        spawnFailures = try c.decode([String: Int].self, forKey: .spawnFailures)
        ranking = try c.decodeIfPresent([String].self, forKey: .ranking) ?? []
        autoCap = try c.decodeIfPresent(Bool.self, forKey: .autoCap) ?? false
        lane = try c.decodeIfPresent(SwarmLane.self, forKey: .lane) ?? .main
        laneIndex = try c.decodeIfPresent(Int.self, forKey: .laneIndex)
        laneNote = try c.decodeIfPresent(String.self, forKey: .laneNote)
        laneMade = try c.decodeIfPresent(Bool.self, forKey: .laneMade)
        keptBecause = try c.decodeIfPresent(String.self, forKey: .keptBecause)
        setupRun = try c.decodeIfPresent(UUID.self, forKey: .setupRun)
        hold = try c.decodeIfPresent(SwarmHold.self, forKey: .hold)
        waitingOn = try c.decodeIfPresent([String].self, forKey: .waitingOn) ?? []
        claimFailures = try c.decodeIfPresent([String: ClaimFailure].self, forKey: .claimFailures) ?? [:]
        returns = try c.decodeIfPresent([String: TaskReturns].self, forKey: .returns) ?? [:]
        stopCause = try c.decodeIfPresent(SwarmStopCause.self, forKey: .stopCause)
        launchRetry = try c.decodeIfPresent(LaunchRetry.self, forKey: .launchRetry)
    }

    /// An auto swarm that now runs wider work: `cap` goes up to `auto`, never down (agents may be
    /// working above it). False, and nothing changes, for a swarm whose cap was set by hand.
    @discardableResult
    public mutating func raiseAutoCap(to auto: Int) -> Bool {
        let wanted = SwarmAutoCap.resolve(width: auto)
        guard autoCap, wanted > cap else { return false }
        cap = wanted
        return true
    }

    public func agent(_ session: UUID) -> SwarmAgentRecord? { agents.first { $0.session == session } }

    public mutating func update(_ session: UUID, _ change: (inout SwarmAgentRecord) -> Void) {
        guard let i = agents.firstIndex(where: { $0.session == session }) else { return }
        change(&agents[i])
    }

    /// Agents on a task, those that wait on a person included: while there is one, the swarm has
    /// not finished.
    public var activeCount: Int { agents.filter { $0.state == .starting || $0.state == .working }.count }

    /// Agents on a task that wait on a person.
    public var blockedCount: Int { agents.filter { $0.state == .working && $0.waitsOnPerson == true }.count }
    /// Agents on a task that wait for other work.
    public var waitingOnWorkCount: Int { agents.filter { $0.state == .working && $0.waitsOnWork == true }.count }

    /// Slots in use: the free-slot count is `cap` minus this. At most `cap` blocked agents go
    /// uncounted, so one cause that blocks every agent (an expired login) does not open a tab for
    /// each ready task.
    public var slotsUsed: Int { activeCount - min(blockedCount + waitingOnWorkCount, cap) }

    public func load(of pool: PoolID) -> Int { agents.filter { $0.fillsSlot && $0.block.block.pool == pool }.count }

    public func poolCap(_ pool: PoolID) -> Int? { poolCaps[pool.rawValue] }

    /// The ready tasks on hold, and those it cannot claim when that is all it has to do.
    public var stalledOn: [String] {
        guard state == .running else { return [] }
        let onHold = held.intersection(waiting.map(\.task))
        return (activeCount == 0 ? onHold.union(claimFailures.keys) : onHold).sorted()
    }
}

/// One line of `swarm-log/<swarm id>.jsonl` (spec §2).
public struct SwarmLogEntry: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case launch, claim, conflict, spawn, spawnFailed, reuse, resetFailed, prompt, stuck
        case close, reopen, released, handoff, spill, pause, resume, drain, stop, error, reestimate
        /// An agent's turn ended on a need: the task now depends on it and the agent left the swarm.
        case need
        /// A swarm parked behind other work, woken when it clears, or adopted from another swarm.
        case park, wake, adopt
        /// A silent or ended agent's task went back to open; its tab stays.
        case reclaim
        /// The swarm's branch and worktree: made, kept or removed.
        case lane
        /// An agent that had stopped was told that what it waits for landed, or to look again.
        case wakeAgent
        /// What an attempt at a task took (`SwarmLogEntry.cost`).
        case cost
    }
    public var at: Date
    public var kind: Kind
    public var task: String?
    public var session: UUID?
    public var detail: String
    public var cost: TaskCost? = nil
    public init(at: Date, kind: Kind, task: String? = nil, session: UUID? = nil, detail: String = "", cost: TaskCost? = nil) {
        self.at = at; self.kind = kind; self.task = task; self.session = session; self.detail = detail; self.cost = cost
    }
}
