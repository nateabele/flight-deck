import Foundation

/// Where one landing is. `LandingPolicy` is the only thing that moves it.
public enum LandingStage: String, Codable, Sendable, CaseIterable {
    /// The lane claims nothing new and finishes what it has started.
    case draining
    /// Quiet, and waiting for the project's one landing turn.
    case queued
    case merging
    /// The merge stopped on files that only an agent can settle.
    case conflict
    case testing
    /// The same merge again, because one red run can be a flaky test.
    case retesting
    /// Main without the branch, to learn whose failure it is.
    case testingMain
    /// An agent reads the logs to say which task broke what.
    case triage
    case fixing
    case waitingForMain
    case landed
    case halted
}

/// One landing: a lane's finished work on its way to main.
public struct LandingRun: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var project: String
    public var intake: UUID
    public var swarm: UUID
    public var title: String
    public var branch: String
    public var worktree: String
    /// The closed waves this landing brings to main, all recorded as landed together. Taken when the
    /// lane is quiet, because one more can close while it drains. Set it at the start too: if the run
    /// halts while it drains, these are what it covered. Empty for work outside any wave.
    public var waves: Set<Int>
    public var stage: LandingStage
    /// When it entered `stage`.
    public var since: Date
    public var startedAt: Date
    /// When this merge, or the passed one it was rebuilt from, began to wait for main. The 5 and
    /// 30 minute limits count from here: `since` starts again at each rebuild.
    public var waitingSince: Date?
    public var laneTip: String?
    /// The commit every merge is built from: the lane's tip, or the last resolved merge, so that
    /// main moving does not ask an agent to settle the same conflict again.
    public var source: String?
    /// The main commit that `merge` is built on.
    public var mainTip: String?
    /// The merge commit to test and land. nil while there is none that could land.
    public var merge: String?
    /// Whether a test run of `merge`, or of the merge it was rebuilt from, was green. Without it a
    /// rebuild is always tested: a landing let through because main was red was never seen green.
    public var passed: Bool
    /// The test runs of the current merge, oldest first. A run of an earlier merge must not be
    /// judged with them, so a merge that needs tests starts with none.
    public var gates: [UUID]
    /// How often main moved in a way that costs another test, since the last `draining`.
    public var attempts: Int
    /// Merges rebuilt since the last test.
    public var rebuilds: Int
    /// How often the merge conflicted since the last `draining`.
    public var conflictCount: Int
    /// How often the branch was given fixes to make. Closed fixes do not clear it, or a branch that
    /// never gets green would go round for ever. Only a person's Retry does.
    public var fixRounds: Int
    public var conflicts: [String]
    public var failures: [String]
    /// The tasks whose closing ends `fixing`. A halt keeps them, so that a retry can wait for them.
    public var fixes: [String]
    /// Why it halted, or what is in the way in `waitingForMain`. nil in every other case.
    public var reason: String?

    public init(id: UUID = UUID(), project: String, intake: UUID, swarm: UUID, title: String, branch: String,
                worktree: String, waves: Set<Int>, stage: LandingStage = .draining, since: Date, startedAt: Date,
                waitingSince: Date? = nil, laneTip: String? = nil, source: String? = nil, mainTip: String? = nil,
                merge: String? = nil, passed: Bool = false, gates: [UUID] = [], attempts: Int = 0, rebuilds: Int = 0,
                conflictCount: Int = 0, fixRounds: Int = 0, conflicts: [String] = [], failures: [String] = [],
                fixes: [String] = [], reason: String? = nil) {
        self.id = id
        self.project = project
        self.intake = intake
        self.swarm = swarm
        self.title = title
        self.branch = branch
        self.worktree = worktree
        self.waves = waves
        self.stage = stage
        self.since = since
        self.startedAt = startedAt
        self.waitingSince = waitingSince
        self.laneTip = laneTip
        self.source = source
        self.mainTip = mainTip
        self.merge = merge
        self.passed = passed
        self.gates = gates
        self.attempts = attempts
        self.rebuilds = rebuilds
        self.conflictCount = conflictCount
        self.fixRounds = fixRounds
        self.conflicts = conflicts
        self.failures = failures
        self.fixes = fixes
        self.reason = reason
    }

    /// Only what says which landing this is, and where, is required. A missing detail must not
    /// lose the run, and with it a branch's way to main.
    ///
    /// A run that could not go on is not left where it is. A stage this build does not know halts,
    /// and one saved without what it needs starts over.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        project = try c.decode(String.self, forKey: .project)
        intake = try c.decode(UUID.self, forKey: .intake)
        swarm = try c.decode(UUID.self, forKey: .swarm)
        branch = try c.decode(String.self, forKey: .branch)
        worktree = try c.decode(String.self, forKey: .worktree)
        let known = LandingStage(rawValue: try c.decode(String.self, forKey: .stage))
        stage = known ?? .halted
        since = try c.decode(Date.self, forKey: .since)
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt) ?? since
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? branch
        waves = try c.decodeIfPresent(Set<Int>.self, forKey: .waves) ?? []
        waitingSince = try c.decodeIfPresent(Date.self, forKey: .waitingSince)
        laneTip = try c.decodeIfPresent(String.self, forKey: .laneTip)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? laneTip
        mainTip = try c.decodeIfPresent(String.self, forKey: .mainTip)
        merge = try c.decodeIfPresent(String.self, forKey: .merge)
        passed = try c.decodeIfPresent(Bool.self, forKey: .passed) ?? false
        gates = try c.decodeIfPresent([UUID].self, forKey: .gates) ?? []
        attempts = try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        rebuilds = try c.decodeIfPresent(Int.self, forKey: .rebuilds) ?? 0
        conflictCount = try c.decodeIfPresent(Int.self, forKey: .conflictCount) ?? 0
        fixRounds = try c.decodeIfPresent(Int.self, forKey: .fixRounds) ?? 0
        conflicts = try c.decodeIfPresent([String].self, forKey: .conflicts) ?? []
        failures = try c.decodeIfPresent([String].self, forKey: .failures) ?? []
        fixes = try c.decodeIfPresent([String].self, forKey: .fixes) ?? []
        reason = known == nil ? "saved by a newer Flight Deck" : try c.decodeIfPresent(String.self, forKey: .reason)
        if !hasWhatItNeeds { startOver() }
    }

    /// Whether some event can still move the run on. A result must name the run's `source`, main and
    /// merge, so a run without them would ignore every one.
    private var hasWhatItNeeds: Bool {
        switch stage {
        case .draining, .landed, .halted: true
        case .queued: source != nil
        case .merging: source != nil && mainTip != nil
        case .conflict: source != nil && mainTip != nil && !conflicts.isEmpty
        case .testing, .retesting, .testingMain, .triage, .waitingForMain: source != nil && mainTip != nil && merge != nil
        case .fixing: !fixes.isEmpty
        }
    }

    /// Back to `draining`. The lane is about to change, so nothing known about the old merge may
    /// carry over: a `passed` left here would put the lane's new commits on main untested. `waves`
    /// stays until the lane is quiet, only so that the run can still be named, and `fixRounds` stays.
    mutating func startOver() {
        stage = .draining
        waitingSince = nil
        laneTip = nil
        source = nil
        mainTip = nil
        merge = nil
        passed = false
        gates = []
        attempts = 0
        rebuilds = 0
        conflictCount = 0
        conflicts = []
        failures = []
        fixes = []
        reason = nil
    }

    /// The wave to name in text: the newest one this landing covers.
    public var wave: Int? { waves.max() }

    /// Halted, or waiting for a file no agent holds. Waiting for an agent has no reason and needs
    /// nobody: that agent commits and the landing goes on.
    public var needsYou: Bool { stage == .halted || (stage == .waitingForMain && reason != nil) }

    /// Whether the lane must claim nothing new. Not while `fixing`: the lane's own agents have to
    /// claim the fix, so a hold there would wait for itself. Not while it waits for a person, who can
    /// be hours away. What the lane commits meanwhile belongs to a later landing: this one goes on
    /// from its `source`, not from the branch.
    public var holdsClaims: Bool { stage != .fixing && stage != .landed && !needsYou }

    /// Whether the lane's tip is taken for this landing, so that nothing may change the lane's code. Not while it
    /// drains: the tip is taken once the lane is quiet, and an agent that stopped for code that main has can only
    /// become quiet when main comes in.
    public var holdsLaneTip: Bool { holdsClaims && stage != .draining }
}

/// The saved runs of a project. Decoding skips a run it cannot read, and counts it: one bad run
/// must not lose the others.
public struct LandingRuns: Codable, Equatable, Sendable {
    public var runs: [LandingRun]
    /// How many entries could not be read. Not saved.
    public private(set) var lost = 0

    public init(_ runs: [LandingRun] = []) { self.runs = runs }

    public init(from decoder: Decoder) throws {
        let all = try decoder.singleValueContainer().decode([Lossy<LandingRun>].self)
        runs = all.compactMap(\.value)
        lost = all.count - runs.count
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(runs)
    }
}

/// What a landing asks the Integrator.
public enum LandingAsk: Equatable, Sendable {
    case conflict([String])
    case failed(logs: [URL], main: URL?, failures: [String], undecided: Bool)
}

/// The agent a landing turns to for what code cannot judge.
@MainActor public protocol LandingHelper: AnyObject {
    /// False when the question could not be put to it.
    func ask(_ ask: LandingAsk, run: LandingRun) async -> Bool
    func retire(project: String)
}
