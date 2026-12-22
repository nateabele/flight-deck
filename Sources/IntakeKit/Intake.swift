import Foundation

public enum Preset: String, Codable, Sendable {
    case bead, sketch, featurePlan, fullPlan

    /// Agents are offered `singleTask` (triage's schema); storage keeps writing `bead`, so intakes
    /// on disk and the phone's wire are untouched. Both spellings decode to `.bead`.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let preset = raw == "singleTask" ? Preset.bead : Preset(rawValue: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown preset \(raw)"))
        }
        self = preset
    }
}

public enum IntakeState: String, Codable, Sendable {
    case triaging, needsAnswers, awaitingChoice, parked, review, releasing, released
    case partiallyReleased, failed, interrupted, discarded
    /// Between choosing a fidelity above Bead and the round engine actually starting: the
    /// chosen preset has been expanded into a `RoundConfig` (or the human is editing one) but
    /// no tape has run yet. Not `needsAttention` — once a tape exists its own status is what
    /// should pull the eye (Task 11), not the fact that shaping is in progress.
    case shaping

    public var needsAttention: Bool {
        switch self {
        case .needsAnswers, .awaitingChoice, .review, .partiallyReleased, .failed, .interrupted:
            true
        default:
            false
        }
    }
}

/// One live headless conversation: which agent, its own session id, and the model/effort it ran
/// at. Persisted in `intake.json` (the triage session) under the key `harness` — the name the
/// agent field had when this type was `HarnessSession` — so the key stays while the Swift name
/// moved to `agent` (unify brief R1). Renaming the key would make every saved intake fail to
/// decode.
public struct HeadlessSession: Codable, Equatable, Sendable {
    public var agent: AgentID
    public var sessionID: String
    public var model: String
    public var effort: String
    public init(agent: AgentID, sessionID: String, model: String, effort: String) {
        self.agent = agent
        self.sessionID = sessionID
        self.model = model
        self.effort = effort
    }

    private enum CodingKeys: String, CodingKey {
        case agent = "harness"
        case sessionID, model, effort
    }
}

public struct TriageExchange: Codable, Equatable, Sendable {
    public var questions: [String]
    public var answers: [String]?
    /// Choice-style versions of `questions`, nil when the agent sent only strings. Optional so
    /// every intake.json written before this decodes unchanged.
    public var structured: [StructuredQuestion]?
    public var structuredAnswers: [StructuredAnswer]?
    public init(questions: [String], answers: [String]? = nil,
                structured: [StructuredQuestion]? = nil, structuredAnswers: [StructuredAnswer]? = nil) {
        self.questions = questions
        self.answers = answers
        self.structured = structured
        self.structuredAnswers = structuredAnswers
    }
}

public struct ReleaseRecord: Codable, Equatable, Sendable {
    public var releasedAt: Date
    public var appliedSteps: Int
    public var idMap: [String: String]
    public var error: String?
    /// Delivery failures (a reclaim, or a comment on the task) from `IntakeDelivery`. Kept apart from
    /// `error` because they never make a release partial — the beads were written either way,
    /// and only the notice to a holder went missing.
    public var warnings: [String]
    /// The warnings a quit would owe: the release is recorded before its tasks' holders are told.
    /// Emptied once they have been; the next launch moves any left into `warnings`.
    public var untold: [String]
    public init(releasedAt: Date, appliedSteps: Int, idMap: [String: String], error: String? = nil,
                warnings: [String] = [], untold: [String] = []) {
        self.releasedAt = releasedAt
        self.appliedSteps = appliedSteps
        self.idMap = idMap
        self.error = error
        self.warnings = warnings
        self.untold = untold
    }

    enum CodingKeys: String, CodingKey { case releasedAt, appliedSteps, idMap, error, warnings, untold }

    /// `warnings` and `untold` are optional on the wire so a record written before either existed
    /// still loads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        releasedAt = try c.decode(Date.self, forKey: .releasedAt)
        appliedSteps = try c.decode(Int.self, forKey: .appliedSteps)
        idMap = try c.decode([String: String].self, forKey: .idMap)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        warnings = try c.decodeIfPresent([String].self, forKey: .warnings) ?? []
        untold = try c.decodeIfPresent([String].self, forKey: .untold) ?? []
    }
}

public struct Intake: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var projectPath: String
    public var intent: String
    /// A few words naming what the intake is, written by a model from the request
    /// (`IntakeService.generateTitle`). nil until that lands, and on an intake from before titles:
    /// the header then falls back to the request's first clause (`displayTitle`).
    public var title: String?
    public var createdAt: Date
    public var state: IntakeState
    public var recommended: Preset?
    public var recommendationReason: String?
    /// The preset the human actually chose in `.awaitingChoice`/`.review` — distinct from
    /// `recommended`, which is only ever the model's suggestion. Nil until `choose` records
    /// a fidelity above Bead (Task 13 wires this write).
    public var chosenPreset: Preset?
    /// The expanded, possibly human-edited round shape for `chosenPreset`. Nil until shaping
    /// starts, and nil forever for a Bead-fidelity intake, which has no shaping stage at all.
    public var roundConfig: RoundConfig?
    public var triage: HeadlessSession?
    public var exchanges: [TriageExchange]
    public var changeSet: ChangeSet?
    public var failure: String?
    public var rawFailureOutput: String?
    public var release: ReleaseRecord?
    /// The partial release this review finishes (`IntakeService.resumeRelease`): set when a
    /// `partiallyReleased` intake goes back to review, nil otherwise. Its `idMap` is the tasks
    /// already made, which the next release reuses instead of creating again, and which review
    /// refuses to edit or drop: they are in the task tracker, not in the plan, now.
    public var priorRelease: ReleaseRecord?
    /// Keyed by stable index (`ReviewAmendments`: base op i is i, the k-th added op is
    /// `changeSet.ops.count + k`).
    public var ratingOverrides: [Int: DeliveryRating]
    /// The human's review edits to `changeSet`, as the patch a polish round would hand back.
    public var reviewPatch: ChangeSetPatch?
    /// What each review drop removed, keyed by the stable index the user dropped, so a restore is exact.
    public var reviewDrops: [Int: ReviewDrop]
    /// Stable indices of ops whose drift the human confirmed.
    public var confirmedDrift: Set<Int>
    /// The swarms launched for this intake's tasks, oldest first.
    public var swarmIDs: [UUID]
    /// The waves a re-estimate has fired for, so a relaunch never fires one twice: raw `TaskSet`
    /// waves (0-based), where `lastReestimatedWave` holds the label a person reads.
    public var reestimatedWaves: Set<Int>
    /// The wording this intake's planner estimates were written under. Set on an intake made by a
    /// build whose prompts ask for agent wall time; nil (every older intake) reads as legacy.
    public var estimateBasis: EstimateBasis?
    /// The wave after which the last re-estimate was applied, as a person counts it: the planned
    /// wave number (the raw `TaskSet` wave + 1), as the graph's bands and "wave n of N" number it.
    /// Nil until one is applied.
    public var lastReestimatedWave: Int?
    /// Files and folders outside the project the human let planning read, read-only, because the
    /// request names them (`NamedPaths`). Empty when none were granted, and on every older intake.
    public var namedPaths: [String]

    /// Base indices the review dropped: a view over `reviewPatch.remove`. Setting it rewrites
    /// `remove`, and clears the patch when nothing else is in it. Never encoded on its own.
    public var droppedOps: Set<Int> {
        get { Set(reviewPatch?.remove ?? []) }
        set {
            var patch = reviewPatch ?? ChangeSetPatch()
            patch.remove = newValue.sorted()
            reviewPatch = patch == ChangeSetPatch() ? nil : patch
        }
    }

    /// Create a new intake with the given project path and intent.
    /// - Parameters:
    ///   - projectPath: Path to the project.
    ///   - intent: Description of the requested work.
    ///   - createdAt: Timestamp for intake creation; rounded to millisecond precision because
    ///     persisted dates via ISO8601 with fractional seconds carry millisecond precision only.
    ///     An unrounded date would not equal itself after save/load. Defaults to the current time.
    ///   - id: A caller-chosen id; the phone mints its intake's id before the Mac has heard of it,
    ///     so it can open that intake's screen at once. Defaults to a fresh one.
    public init(
        projectPath: String,
        intent: String,
        createdAt: Date = Date(),
        id: UUID = UUID()
    ) {
        self.id = id
        self.projectPath = projectPath
        self.intent = intent
        // Round to milliseconds: ISO8601 with fractional seconds preserves millisecond precision.
        // Sub-millisecond precision is lost in the round-trip, so we truncate to ensure
        // save/load equality and reliable newest-first ordering across multiple intakes.
        let interval = createdAt.timeIntervalSince1970
        let rounded = (interval * 1000).rounded() / 1000
        self.createdAt = Date(timeIntervalSince1970: rounded)
        self.state = .triaging
        self.recommended = nil
        self.recommendationReason = nil
        self.chosenPreset = nil
        self.roundConfig = nil
        self.triage = nil
        self.exchanges = []
        self.changeSet = nil
        self.failure = nil
        self.rawFailureOutput = nil
        self.release = nil
        self.priorRelease = nil
        self.ratingOverrides = [:]
        self.reviewPatch = nil
        self.reviewDrops = [:]
        self.confirmedDrift = Set<Int>()
        self.swarmIDs = []
        self.reestimatedWaves = Set<Int>()
        self.lastReestimatedWave = nil
        self.namedPaths = []
        self.estimateBasis = nil
    }

    enum CodingKeys: String, CodingKey {
        case id, projectPath, intent, title, createdAt, state, recommended, recommendationReason
        case chosenPreset, roundConfig
        case triage, exchanges, changeSet, failure, rawFailureOutput, release, priorRelease
        case ratingOverrides, reviewPatch, reviewDrops, droppedOps, confirmedDrift
        case swarmIDs, reestimatedWaves, lastReestimatedWave, namedPaths, estimateBasis
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        projectPath = try container.decode(String.self, forKey: .projectPath)
        intent = try container.decode(String.self, forKey: .intent)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        state = try container.decode(IntakeState.self, forKey: .state)
        recommended = try container.decodeIfPresent(Preset.self, forKey: .recommended)
        recommendationReason = try container.decodeIfPresent(String.self, forKey: .recommendationReason)
        // Both absent on any intake saved before shaping existed — decodeIfPresent keeps that
        // fixture loading unchanged.
        chosenPreset = try container.decodeIfPresent(Preset.self, forKey: .chosenPreset)
        roundConfig = try container.decodeIfPresent(RoundConfig.self, forKey: .roundConfig)
        triage = try container.decodeIfPresent(HeadlessSession.self, forKey: .triage)
        exchanges = try container.decodeIfPresent([TriageExchange].self, forKey: .exchanges) ?? []
        changeSet = try container.decodeIfPresent(ChangeSet.self, forKey: .changeSet)
        failure = try container.decodeIfPresent(String.self, forKey: .failure)
        rawFailureOutput = try container.decodeIfPresent(String.self, forKey: .rawFailureOutput)
        release = try container.decodeIfPresent(ReleaseRecord.self, forKey: .release)
        priorRelease = try container.decodeIfPresent(ReleaseRecord.self, forKey: .priorRelease)
        ratingOverrides = try container.decodeIfPresent([Int: DeliveryRating].self, forKey: .ratingOverrides) ?? [:]
        reviewPatch = try container.decodeIfPresent(ChangeSetPatch.self, forKey: .reviewPatch)
        reviewDrops = try container.decodeIfPresent([Int: ReviewDrop].self, forKey: .reviewDrops) ?? [:]
        let confirmedDriftArray = try container.decodeIfPresent([Int].self, forKey: .confirmedDrift) ?? []
        confirmedDrift = Set(confirmedDriftArray)
        swarmIDs = try container.decodeIfPresent([UUID].self, forKey: .swarmIDs) ?? []
        reestimatedWaves = Set(try container.decodeIfPresent([Int].self, forKey: .reestimatedWaves) ?? [])
        lastReestimatedWave = try container.decodeIfPresent(Int.self, forKey: .lastReestimatedWave)
        namedPaths = try container.decodeIfPresent([String].self, forKey: .namedPaths) ?? []
        estimateBasis = try container.decodeIfPresent(EstimateBasis.self, forKey: .estimateBasis)
        // Written before the review patch: the dropped indices are the patch's `remove`.
        let legacyDropped = try container.decodeIfPresent([Int].self, forKey: .droppedOps) ?? []
        if let changeSet, !legacyDropped.isEmpty {
            // Drop through review so each legacy drop takes its edges and follow-ups with it.
            var amendments = ReviewAmendments(base: changeSet, patch: reviewPatch, drops: reviewDrops)
            for i in legacyDropped where changeSet.ops.indices.contains(i) && !amendments.patch.remove.contains(i) {
                amendments.drop(i)
            }
            reviewPatch = amendments.patch == ChangeSetPatch() ? nil : amendments.patch
            reviewDrops = amendments.drops
        } else if !legacyDropped.isEmpty {
            droppedOps = droppedOps.union(legacyDropped)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(projectPath, forKey: .projectPath)
        try container.encode(intent, forKey: .intent)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(recommended, forKey: .recommended)
        try container.encodeIfPresent(recommendationReason, forKey: .recommendationReason)
        try container.encodeIfPresent(chosenPreset, forKey: .chosenPreset)
        try container.encodeIfPresent(roundConfig, forKey: .roundConfig)
        try container.encodeIfPresent(triage, forKey: .triage)
        try container.encode(exchanges, forKey: .exchanges)
        try container.encodeIfPresent(changeSet, forKey: .changeSet)
        try container.encodeIfPresent(failure, forKey: .failure)
        try container.encodeIfPresent(rawFailureOutput, forKey: .rawFailureOutput)
        try container.encodeIfPresent(release, forKey: .release)
        try container.encodeIfPresent(priorRelease, forKey: .priorRelease)
        if !ratingOverrides.isEmpty {
            try container.encode(ratingOverrides, forKey: .ratingOverrides)
        }
        try container.encodeIfPresent(reviewPatch, forKey: .reviewPatch)
        if !reviewDrops.isEmpty { try container.encode(reviewDrops, forKey: .reviewDrops) }
        let confirmedDriftArray = Array(confirmedDrift).sorted()
        if !confirmedDriftArray.isEmpty {
            try container.encode(confirmedDriftArray, forKey: .confirmedDrift)
        }
        if !swarmIDs.isEmpty { try container.encode(swarmIDs, forKey: .swarmIDs) }
        if !reestimatedWaves.isEmpty { try container.encode(reestimatedWaves.sorted(), forKey: .reestimatedWaves) }
        try container.encodeIfPresent(lastReestimatedWave, forKey: .lastReestimatedWave)
        if !namedPaths.isEmpty { try container.encode(namedPaths, forKey: .namedPaths) }
        try container.encodeIfPresent(estimateBasis, forKey: .estimateBasis)
    }
}
