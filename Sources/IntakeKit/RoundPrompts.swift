import Foundation

/// Draft round's structured output: the whole plan as markdown, nothing else — there is
/// nothing yet to diff a first draft against.
public struct DraftOutput: Codable, Sendable {
    public var plan: String
    public init(plan: String) { self.plan = plan }
}

/// One proposed edit to a plan file. Synthesis and refinement-review both emit these instead
/// of writing the plan themselves — only Integrate is allowed to touch it — so `edit` has to
/// be precise enough for another agent to apply blind: a git-diff-style hunk, or exact
/// replacement instructions.
public struct ProposedChange: Codable, Equatable, Sendable {
    public var section: String
    public var rationale: String
    public var edit: String
    /// A reviewer's issue aimed at a visual (spec §11, wave 2): which visual, and the node or
    /// element on it. nil for an ordinary change, and on every change stored before visuals.
    public var visual: VisualIssueTarget?
    public init(section: String, rationale: String, edit: String, visual: VisualIssueTarget? = nil) {
        self.section = section
        self.rationale = rationale
        self.edit = edit
        self.visual = visual
    }
}

/// Synthesis and refinement-review's shared shape: the edits being proposed, plus a
/// one-line summary of what changed and why.
public struct ReviewOutput: Codable, Sendable {
    public var changes: [ProposedChange]
    public var summary: String
    public init(changes: [ProposedChange], summary: String) {
        self.changes = changes
        self.summary = summary
    }
}

/// Integrate's report of what it did with the reviewer's proposed changes. `disagree`
/// changes are NOT applied — this is also the signal `TapePlanner`'s caller uses to decide
/// whether another refinement round is worth running.
///
/// `verdicts` names which change got which verdict (by 0-based index into the round's
/// `changes.json`); nil from an integrator — or a stored output — that predates it. The
/// counts stay in the schema beside it, and `tally(forChanges:)` is the one place that
/// decides which of the two the totals come from.
public struct IntegrateOutput: Codable, Sendable {
    public var agree: Int
    public var somewhat: Int
    public var disagree: Int
    public var notes: String
    public var verdicts: [ChangeVerdict]?
    /// The integrator's issue groups on a cross-check round; nil off a normal round, or from an
    /// integrator (or stored output) that predates cross-check. Read through
    /// `clusters(forChanges:)`, never directly — this is the raw, uncleaned reply.
    public var clusters: [[Int]]?
    /// Visuals the integrator asks for (spec §11, wave 2): each with the `pending` placeholder it
    /// wrote into the plan. nil from an integrator that was offered no visuals.
    public var visualRequests: [RoundVisualRequest]?
    /// Alternates it proposes for visuals that already exist; never a new primary (D16).
    public var alternates: [RoundAlternateProposal]?
    public init(agree: Int, somewhat: Int, disagree: Int, notes: String, verdicts: [ChangeVerdict]? = nil,
                clusters: [[Int]]? = nil, visualRequests: [RoundVisualRequest]? = nil,
                alternates: [RoundAlternateProposal]? = nil) {
        self.agree = agree
        self.somewhat = somewhat
        self.disagree = disagree
        self.notes = notes
        self.verdicts = verdicts
        self.clusters = clusters
        self.visualRequests = visualRequests
        self.alternates = alternates
    }

    /// The verdict list cleaned against a round of `count` changes: indices outside it are
    /// dropped, a repeated index keeps its first verdict, and the result is in index order.
    /// nil when there is no list (or an empty one) — the counts are then all there is.
    public func verdicts(forChanges count: Int) -> [ChangeVerdict]? {
        guard let verdicts, !verdicts.isEmpty else { return nil }
        var seen = Set<Int>()
        return verdicts.filter { (0..<count).contains($0.index) && seen.insert($0.index).inserted }
            .sorted { $0.index < $1.index }
    }

    /// The integrator's issue groups for a cross-check round of `count` changes, cleaned.
    public func clusters(forChanges count: Int) -> [[Int]]? { IssueClusters.clean(clusters, count: count) }

    /// The round's totals: counted from the cleaned verdict list when there is one, else the
    /// integrator's own counts. The list wins because the two can disagree and only the list
    /// says which change each verdict belongs to.
    public func tally(forChanges count: Int) -> VerdictTally {
        guard let list = verdicts(forChanges: count) else {
            return VerdictTally(agree: agree, somewhat: somewhat, disagree: disagree)
        }
        return VerdictTally(agree: list.filter { $0.verdict == .agree }.count,
                            somewhat: list.filter { $0.verdict == .somewhat }.count,
                            disagree: list.filter { $0.verdict == .disagree }.count)
    }
}

/// How the integrator judged one proposed change — the methodology's graded answer.
public enum Verdict: String, Codable, Sendable, CaseIterable { case agree, somewhat, disagree }

/// One entry of `IntegrateOutput.verdicts` and of a checkpoint's `verdicts.json`: the verdict
/// on the proposed change at `index` (0-based) in that round's `changes.json`.
public struct ChangeVerdict: Codable, Equatable, Sendable {
    public var index: Int
    public var verdict: Verdict
    public init(index: Int, verdict: Verdict) {
        self.index = index
        self.verdict = verdict
    }
}

/// Encode's reply: the change set it wrote from the plan, plus a one-line summary. Polish,
/// fresh eyes and dedup answer with a `ChangeSetPatchOutput` instead.
public struct ChangeSetOutput: Codable, Sendable {
    public var changeSet: ChangeSet
    public var summary: String
    public init(changeSet: ChangeSet, summary: String) {
        self.changeSet = changeSet
        self.summary = summary
    }
}

/// Strict-mode schemas for every round's output shape, built the same way `Triage.schemaJSON`
/// is: every object declares `additionalProperties: false` and lists every property in
/// `required`. Synthesis reuses `review` (both hand back `changes[]` + `summary`), and
/// polish, fresh eyes and dedup share `patch`.
public enum RoundSchemas {
    public static let draft = """
    {"type":"object","additionalProperties":false,"required":["plan"],
     "properties":{"plan":{"type":"string"}}}
    """

    private static let proposedChange = """
    {"type":"object","additionalProperties":false,"required":["section","rationale","edit"],
     "properties":{"section":{"type":"string"},"rationale":{"type":"string"},"edit":{"type":"string"}}}
    """

    public static let review = """
    {"type":"object","additionalProperties":false,"required":["changes","summary"],
     "properties":{"changes":{"type":"array","items":\(proposedChange)},"summary":{"type":"string"}}}
    """

    private static let changeVerdict = """
    {"type":"object","additionalProperties":false,"required":["index","verdict"],
     "properties":{"index":{"type":"integer"},"verdict":{"type":"string","enum":["agree","somewhat","disagree"]}}}
    """

    public static let integrate = """
    {"type":"object","additionalProperties":false,
     "required":["agree","somewhat","disagree","notes","verdicts"],
     "properties":{"agree":{"type":"integer"},"somewhat":{"type":"integer"},
                   "disagree":{"type":"integer"},"notes":{"type":"string"},
                   "verdicts":{"type":"array","items":\(changeVerdict)}}}
    """

    /// A cross-check round's integrate: today's shape plus the issue groups (coverage spec §4.2).
    /// A separate schema so an ordinary round's reply is exactly what it was.
    public static let integrateClustered = """
    {"type":"object","additionalProperties":false,
     "required":["agree","somewhat","disagree","notes","verdicts","clusters"],
     "properties":{"agree":{"type":"integer"},"somewhat":{"type":"integer"},
                   "disagree":{"type":"integer"},"notes":{"type":"string"},
                   "verdicts":{"type":"array","items":\(changeVerdict)},
                   "clusters":{"type":"array","items":{"type":"array","items":{"type":"integer"}}}}}
    """

    // MARK: Visual rounds (spec §11, wave 2)
    //
    // Separate schemas, used only when a round is offered visuals, so a round on a plan with
    // none sends exactly the schema it always did.

    private static let visualTarget = """
    {"type":["object","null"],"additionalProperties":false,"required":["visualID","target"],
     "properties":{"visualID":{"type":"string"},"target":{"type":["string","null"]}}}
    """

    private static let proposedChangeOnVisual = """
    {"type":"object","additionalProperties":false,"required":["section","rationale","edit","visual"],
     "properties":{"section":{"type":"string"},"rationale":{"type":"string"},"edit":{"type":"string"},
                   "visual":\(visualTarget)}}
    """

    /// `review` with each change's optional `visual`: an issue aimed at a visual and a pin target.
    public static let reviewVisual = """
    {"type":"object","additionalProperties":false,"required":["changes","summary"],
     "properties":{"changes":{"type":"array","items":\(proposedChangeOnVisual)},"summary":{"type":"string"}}}
    """

    private static let visualRequest = """
    {"type":"object","additionalProperties":false,"required":["id","kind","brief","reason"],
     "properties":{"id":{"type":"string"},"kind":{"type":"string"},"brief":{"type":"string"},"reason":{"type":"string"}}}
    """

    private static let alternateProposal = """
    {"type":"object","additionalProperties":false,"required":["visualID","kind","brief","reason"],
     "properties":{"visualID":{"type":"string"},"kind":{"type":"string"},"brief":{"type":"string"},"reason":{"type":"string"}}}
    """

    /// The integrate schema, plain or clustered, with `visualRequests` and `alternates` when the
    /// round is offered visuals.
    public static func integrateSchema(clustered: Bool, visuals: Bool) -> String {
        let base = clustered ? integrateClustered : integrate
        guard visuals else { return base }
        // The top-level object's `required` and `properties` come first in the text; the nested
        // verdict object's must not gain the two fields.
        let marker = #""properties":{"#
        let required = #""required":["#
        var out = base
        guard let r = out.range(of: required) else { return base }
        out.replaceSubrange(r, with: required + #""visualRequests","alternates","#)
        guard let range = out.range(of: marker) else { return base }
        out.replaceSubrange(range, with: marker + #""visualRequests":{"type":"array","items":"# + visualRequest + "},"
                            + #""alternates":{"type":"array","items":"# + alternateProposal + "},")
        return out
    }

    /// Embeds `Triage.changeSetSchemaFragment` exactly, rather than a hand-copied twin that
    /// could drift from it — encode hands back the same `{graphObservedAt, ops}` shape triage
    /// does at Single-task fidelity.
    public static let changeSet = """
    {"type":"object","additionalProperties":false,"required":["changeSet","summary"],
     "properties":{"changeSet":\(Triage.changeSetSchemaFragment),"summary":{"type":"string"}}}
    """

    /// Polish, fresh eyes and dedup: a `ChangeSetPatch` and a summary. Its ops are `Triage.op`
    /// exactly, so a revised op is held to the shape encode's are.
    public static let patch = """
    {"type":"object","additionalProperties":false,"required":["patch","summary"],
     "properties":{"patch":{"type":"object","additionalProperties":false,"required":["remove","replace","add","redirect"],
       "properties":{"remove":{"type":"array","items":{"type":"integer"}},
                     "replace":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["index","op"],
                                "properties":{"index":{"type":"integer"},"op":\(Triage.op)}}},
                     "add":{"type":"array","items":\(Triage.op)},
                     "redirect":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["from","to"],
                                 "properties":{"from":{"type":"string"},"to":{"type":"string"}}}}}},
      "summary":{"type":"string"}}}
    """
}

/// The three `bv` robot reports FD itself runs against a polish round's shadow graph
/// (`RoundExecutor.runShadowAnalytics`), as plain read-only files a polish-family prompt
/// points the agent at. Never a `bv --db <path>` invitation for the agent to run itself: a
/// prefix allow like `Bash(bv --db <path> *)` would also match `bv`'s write flags (`--update`,
/// `--rollback`, `--save-baseline`, `--export`, …), so no claude seat is ever granted `bv` at
/// all, and codex's read-only sandbox is not a reason to trust it there either.
public struct ShadowAnalytics: Sendable, Equatable {
    public var insights: String
    public var plan: String
    public var priority: String
    public init(insights: String, plan: String, priority: String) {
        self.insights = insights; self.plan = plan; self.priority = priority
    }
}

/// Everything every round prompt needs about the intake itself. Seat-specific pieces —
/// persona, which files to reference, the round number — are separate function parameters
/// on `RoundPrompts`, since which of them apply differs stage to stage (Integrate, for
/// instance, needs no intent or graph at all).
public struct RoundContext: Sendable {
    public var intent: String
    public var qa: [TriageExchange]
    public var graphFile: String
    public var agentsFile: String?
    public var readmeFile: String?
    /// The pending notes this round consumes.
    public var notes: [PlanNote]
    /// For a note written on a plan other than the one this round reads, the version it was
    /// written on ("Draft · Round 0"); a note on the plan being read is absent.
    public var noteVersions: [UUID: String]
    /// The generated → edited diff of the head checkpoint's plan, already capped
    /// (`PlanLayers.promptDiff`); nil when the human hasn't edited it.
    public var humanEdits: String?
    public var observedAt: Date
    /// The project's task kinds, offered to every round that creates tasks (spec L3-R §4).
    public var kinds: [TaskKind]
    /// What the human decided in ask threads since the last round (spec §11).
    public var threadDecisions: [ThreadDecision]
    /// The plan's visuals a task may cite (spec §12), for encode. Empty for a plan with none.
    public var visuals: [VisualCatalogueEntry]
    /// The entry keys of the plan's `fd-arch` block(s), a task may cite in `archRefs`, for encode
    /// and the change-set rounds. Empty for a plan with no block.
    public var archKeys: [String]
    /// How this project's real task durations compare with its estimates, for the change-set
    /// rounds; nil until it has enough finished tasks.
    public var calibration: EstimateCalibration?
    public init(intent: String, qa: [TriageExchange], graphFile: String, agentsFile: String?,
                readmeFile: String?, notes: [PlanNote] = [], noteVersions: [UUID: String] = [:], humanEdits: String? = nil,
                observedAt: Date, kinds: [TaskKind] = [], threadDecisions: [ThreadDecision] = [],
                visuals: [VisualCatalogueEntry] = [], archKeys: [String] = [],
                calibration: EstimateCalibration? = nil) {
        self.archKeys = archKeys
        self.calibration = calibration
        self.intent = intent
        self.qa = qa
        self.graphFile = graphFile
        self.agentsFile = agentsFile
        self.readmeFile = readmeFile
        self.notes = notes
        self.noteVersions = noteVersions
        self.humanEdits = humanEdits
        self.observedAt = observedAt
        self.kinds = kinds
        self.threadDecisions = threadDecisions
        self.visuals = visuals
    }
}

/// The round engine's prompts (spec §6): one function per stage, each returning plain words
/// plus the schema its stage's `RoundSchemas` member matches. Adapted from the methodology's
/// original prompts, not copied verbatim, except for the pieces `Triage` itself owns — the
/// graph shape and the change-set rules — which are built from `Triage.graphShapeText` /
/// `Triage.changeSetRulesText` rather than a hand copy, so the wording can't drift.
public enum RoundPrompts {
    public struct Malformed: Error, Equatable { public let why: String }

    // MARK: - Shared fragments

    private static func inputFiles(_ c: RoundContext) -> String {
        var files = "- Live task graph: \(c.graphFile)"
        if let agentsFile = c.agentsFile { files += "\n- Project agent instructions: \(agentsFile)" }
        if let readmeFile = c.readmeFile { files += "\n- Project README: \(readmeFile)" }
        return files
    }

    /// Flattens every exchange's parallel `questions`/`answers` arrays into `Q:`/`A:` pairs.
    /// nil when there is nothing to show — a fresh intake with no prior triage turn should
    /// not get an empty "Here is the Q&A transcript" header.
    private static func qaTranscript(_ qa: [TriageExchange]) -> String? {
        let pairs = qa.flatMap { exchange -> [String] in
            let answers = exchange.answers ?? []
            return exchange.questions.enumerated().map { i, q in
                i < answers.count ? "Q: \(q)\nA: \(answers[i])" : "Q: \(q)\nA: (unanswered)"
            }
        }
        return pairs.isEmpty ? nil : pairs.joined(separator: "\n\n")
    }

    /// The intake itself — intent, then the Q&A when there is any. Every seat that judges a
    /// plan is a fresh session that never saw triage, so it needs these in its own prompt:
    /// "the task you were just given" points at a conversation it never had.
    private static func intakeText(_ c: RoundContext) -> String {
        var s = "Intent:\n\(c.intent)"
        if let qa = qaTranscript(c.qa) { s += "\n\nHere is the Q&A transcript so far:\n\(qa)" }
        return s
    }

    /// Everything the human said, in the same words for every stage that takes it — draft,
    /// synthesis, refine, encode, polish, fresh-eyes and dedup: their direct edits to the plan
    /// (as authoritative), their plan-wide notes, then their notes on specific passages. A note
    /// is consumed by whichever round runs next, so a stage that silently dropped it would lose
    /// it for good; one helper for all of them is what keeps that from happening per stage.
    /// Empty when there is nothing to say, so no stage gets a bare header.
    private static func steering(_ c: RoundContext) -> String {
        var s = humanEditsBlock(c.humanEdits)
        if !c.threadDecisions.isEmpty {
            s += "\n\n" + threadDecisionsHeader + "\n" + c.threadDecisions.map(threadDecision).joined(separator: "\n")
        }
        let general = c.notes.filter { $0.anchor == nil }
        if !general.isEmpty {
            let lines = general.map { note in
                note.kind == .comment ? "- \(note.note)" : "- (\(label(note.kind))) \(note.note)"
            }
            s += "\n\nThe human steering this plan says:\n" + lines.joined(separator: "\n")
        }
        let anchored = c.notes.compactMap { note in note.anchor.map { (note, $0) } }
        if !anchored.isEmpty {
            let items = anchored.enumerated().map { i, pair in anchoredNote(i + 1, pair.0, pair.1, version: c.noteVersions[pair.0.id]) }
            s += "\n\nThe human's notes on specific passages of the plan:\n" + items.joined(separator: "\n\n")
        }
        return s
    }

    /// The thread-decisions block's first line (spec §11).
    public static let threadDecisionsHeader = "What the human decided in ask threads since the last round. Each decision is the human's: keep it, and keep the change it made:"

    /// `- "Title", on "quote" (Section): decision`, the decision's further lines and the edit
    /// note indented under it.
    private static func threadDecision(_ d: ThreadDecision) -> String {
        let anchor = d.quote.map { "on \"\($0)\"" + (d.section.map { " (\($0))" } ?? "") } ?? "on the whole plan"
        var lines = d.decision.map { planLines($0) } ?? []
        let first = lines.isEmpty ? "" : " " + lines.removeFirst()
        var s = "- \"\(d.title)\", \(anchor):\(first)"
        s += lines.map { "\n  \($0)" }.joined()
        if d.acceptedEdit { s += "\n  Its change is already in the plan, among the human's edits." }
        return s
    }

    /// The direct-edit block: the words that make the edits authoritative, and the diff that
    /// shows which lines they are. The plan file the seat reads already has the edits in it —
    /// without this block they read as just more plan, free to be "improved" away.
    private static func humanEditsBlock(_ diff: String?) -> String {
        guard let diff, !diff.isEmpty else { return "" }
        return """


        The human edited this plan directly. These edits are authoritative: keep them unless a \
        note explicitly asks otherwise. The plan file already contains them; this diff shows \
        the generated plan (-) against the human's edited plan (+):
        ```diff
        \(diff)
        ```
        """
    }

    private static func label(_ kind: NoteKind) -> String {
        switch kind {
        case .comment: "comment"
        case .question: "question"
        case .mustChange: "must change"
        case .delete: "delete"
        case .replace: "replace"
        }
    }

    /// `n. [kind] in <section>:`, the quoted passage as a `>` block, then what to do with it.
    /// A note written on an earlier version says so after its quote: the passage is quoted as it
    /// read THERE, and may read differently (or be gone) in the plan the round is reading.
    private static func anchoredNote(_ n: Int, _ note: PlanNote, _ anchor: NoteAnchor, version: String? = nil) -> String {
        let indent = "   "
        var s = "\(n). [\(label(note.kind))]" + (anchor.section.map { " in section \"\($0)\"" } ?? "") + ":"
        s += planLines(anchor.quote).map { "\n\(indent)> \($0)" }.joined()
        if let version {
            s += "\n\(indent)(Quoted from the \(version) version of the plan, not the one you are reading; the passage may read differently here, or be gone.)"
        }
        let body = note.note.trimmingCharacters(in: .whitespacesAndNewlines)
        switch note.kind {
        case .comment: if !body.isEmpty { s += "\n\(indent)\(body)" }
        case .question: s += "\n\(indent)Question (answer it in the plan): \(body)"
        case .mustChange: s += "\n\(indent)This must change: \(body)"
        case .delete: s += "\n\(indent)Delete this passage." + (body.isEmpty ? "" : " Why: \(body)")
        case .replace:
            s += "\n\(indent)Replace this passage with:"
            s += planLines(note.note).map { "\n\(indent)\(indent)\($0)" }.joined()
        }
        return s
    }

    /// Points a polish-family seat at the project's agent instructions by path — only when FD
    /// found the file, since naming a missing one sends the agent off to look for it.
    private static func rereadAgents(_ c: RoundContext) -> String {
        c.agentsFile.map { "Reread the project's agent instructions at \($0). " } ?? ""
    }

    /// The extra clause every polish-family round gets once FD has run `bv`'s robot reports
    /// against this round's shadow graph (Task 7b wires this in, `RoundExecutor.polish`): the
    /// model reads what `bv` found AS IF the current change set had already landed, so it sees
    /// the shape its own tasks would actually produce before committing to it — nil when the
    /// shadow or the `bv` runs themselves failed, e.g. the first polish round of a fresh
    /// intake, or a `bv` version too old for one of these flags. The agent reads these files;
    /// it never runs `bv` itself — see `ShadowAnalytics`'s doc comment for why.
    private static func shadowAnalyticsClause(_ analytics: ShadowAnalytics?) -> String {
        guard let analytics else { return "" }
        return """


        `bv`'s graph analytics for this change set, AS IF it were already applied, are at:
        - Insights (bottlenecks, cycles): \(analytics.insights)
        - Execution plan (ready-set width, serial chains): \(analytics.plan)
        - Priority recommendations: \(analytics.priority)

        Read them (do not run `bv` yourself) to find bottlenecks, long serial chains, and \
        narrow ready fronts, and restructure dependencies for parallel work where it doesn't \
        lose correctness.
        """
    }

    /// The read-only inputs every change-set round (encode, polish, fresh-eyes, dedup) is
    /// pointed at. The graph is the one that matters: every existing-task op must copy its
    /// `pre` out of it, and a prompt that never names the file leaves the model guessing at
    /// statuses and assignees — which then fail validation and burn the one correction turn.
    private static func changeSetInputs(_ c: RoundContext) -> String {
        """
        Read-only files:
        \(inputFiles(c))

        \(Triage.graphShapeText(graphFile: c.graphFile))
        """
    }

    /// How plan text is laid out, in the same words for every seat that writes any — a draft,
    /// an `edit` another seat will apply, or the integrated plan itself. The seats hard-wrap
    /// prose at ~80–100 columns out of habit, and a wrapped paragraph edits badly in the plan
    /// editor (it soft-wraps again at its own width, leaving ragged half-lines). The engine
    /// also unwraps whatever comes back (`MarkdownUnwrap`); this keeps the text that way at the
    /// source, including inside an `edit` hunk, which is applied by hand before any unwrap.
    static let planTextRule = "Write each paragraph and each list item as ONE line; never hard-wrap prose at a fixed width. " +
        "Keep a blank line between blocks. Code blocks and tables keep their own line breaks."

    private static func lens(for persona: DrafterPersona) -> String {
        switch persona {
        case .general:
            // The only persona a single-drafter round (Sketch) ever uses — no lens to bias
            // toward, since there is no competing draft to spread disagreement against.
            return ""
        case .arbiter:
            return "\n\nYour lens: global coherence — make sure the plan holds together " +
                   "as one coherent whole, with no section contradicting another."
        case .realist:
            return "\n\nYour lens: implementability and sequencing — make sure every step " +
                   "is concretely doable, in an order that actually works."
        case .coverage:
            return "\n\nYour lens: coverage — make sure every feature, edge case and " +
                   "workflow the intent implies is accounted for."
        case .stressTest:
            return "\n\nYour lens: stress-test — challenge every assumption behind the " +
                   "intent and the plan, and call out where the plan would break."
        }
    }

    // MARK: - Rounds

    public static func draft(_ c: RoundContext, persona: DrafterPersona) -> String {
        var s = """
        You are drafting a plan for this project intake. Write a complete, detailed, \
        granular markdown plan — not an outline, not a summary. \(planTextRule)

        \(intakeText(c))

        Read-only files:
        \(inputFiles(c))

        \(Triage.graphShapeText(graphFile: c.graphFile))
        """
        s += lens(for: persona)
        s += steering(c)
        s += archBlockRules
        s += """


        You are read-only: never run a `br` command that writes, and never edit any file.
        Return only JSON matching the provided schema: `{"plan": "<the plan, as markdown>"}`.
        """
        return AgentVocabulary.closing(s)
    }

    public static func synthesis(_ c: RoundContext, ownDraft: String, otherDrafts: [String]) -> String {
        let others = otherDrafts.map { "- Competing draft: \($0)" }.joined(separator: "\n")
        return AgentVocabulary.closing("""
        You are synthesizing a plan for this project intake. I asked competing models to \
        independently draft the same plan; be intellectually honest about what the \
        competing drafts did better than the draft at \(ownDraft) (yours to revise), and \
        fold it in.

        \(intakeText(c))

        Read-only files:
        - The draft at \(ownDraft) (yours to revise)
        \(others)
        \(inputFiles(c))\(steering(c))\(archBlockRules)

        Read that draft alongside the competing drafts, and return the edits you would make \
        to it (\(ownDraft)) — not a rewrite of the competing drafts — as `changes[]`. Each \
        change names the `section` it touches, the `rationale` (what a competing draft got \
        right that this one didn't), and `edit`: a git-diff-style hunk or exact replacement \
        instructions precise enough that another agent could apply it without guessing. For \
        any plan text in an `edit`: \(planTextRule)

        Return only JSON matching the provided schema: `{"changes": [...], "summary": "..."}`.
        """)
    }

    public static func review(_ c: RoundContext, planFile: String, round: Int) -> String {
        var s = """
        This is refinement round \(round). Carefully review this entire plan and come up \
        with your best revisions to it: \(planFile). I am positive you missed or got wrong \
        at least 40 elements — find them.

        \(intakeText(c))

        Read-only files:
        \(inputFiles(c))
        """
        s += steering(c)
        s += archBlockRules
        s += """


        Return your proposed revisions as `changes[]` — each with `section`, `rationale`, \
        and `edit` (a git-diff-style hunk or exact replacement instructions) — plus a \
        one-line `summary` of what you found. Do not edit \(planFile) yourself; Integrate \
        applies these. For any plan text in an `edit`: \(planTextRule)

        Return only JSON matching the provided schema.
        """
        return AgentVocabulary.closing(s)
    }

    /// `humanEdits` is the head's capped edit diff, the same one the proposing seat saw: the
    /// integrator is the seat that actually rewrites the plan, so it is the one that has to
    /// know which lines were the human's. `clustered` is true only on a cross-check round,
    /// where the changes file interleaves two reviewers' blind proposals (`BlindOrder`) and may
    /// contain the same issue twice — the non-clustered text below is byte-identical to before
    /// `clustered` existed, since a normal round's integrator sees no sign a cross-check is
    /// even possible.
    public static func integrate(planFile: String, changesFile: String, humanEdits: String? = nil,
                                  clustered: Bool = false, visuals: String = "") -> String {
        let clusterBlock = clustered ? """


        Some proposals may be the same issue raised twice. Group every set of proposals that \
        address the same underlying issue in `clusters` (lists of 0-based indices; a proposal \
        in no group stands alone). Apply each issue at most once. Give every proposal a \
        verdict: a duplicate of an issue you applied gets that issue's verdict.
        """ : ""
        let example = clustered
            ? #"`{"agree": N, "somewhat": N, "disagree": N, "notes": "...", "verdicts": [{"index": 0, "verdict": "agree"}, ...], "clusters": [[0, 3], ...]}`"#
            : #"`{"agree": N, "somewhat": N, "disagree": N, "notes": "...", "verdicts": [{"index": 0, "verdict": "agree"}, ...]}`"#
        return AgentVocabulary.closing("""
        Integrate these revisions into `\(planFile)` in place; be meticulous; edit only \
        that file. The proposed changes are in \(changesFile). For any text you add or \
        rewrite: \(planTextRule)\(humanEditsBlock(humanEdits))

        For each proposed change, decide whether you wholeheartedly agree with it, somewhat \
        agree (and apply a modified version of it), or disagree (and leave it out — a \
        disagreed-with change is NOT applied). Report your verdict on every change in \
        `verdicts`, one entry per change, where `index` is the change's 0-based position in \
        \(changesFile). Also report the counts, which must match those verdicts, and a \
        one-line `notes` on what you did and why anything was left out.\(clusterBlock)\(visuals)\(archBlockRules)

        Return only JSON matching the provided schema: \(example).
        """)
    }

    /// What a reviewer or synthesizer reads about the plan's visuals (spec §11): each block's id,
    /// kind, section, the primary's source and, for an agent that can open images headless, its
    /// default snapshot; and how to aim an issue at one. Empty with no visuals.
    public static func visualsForReview(_ visuals: [VisualCatalogueEntry], readsImages: Bool) -> String {
        guard !visuals.isEmpty else { return "" }
        let list = visuals.map { v in
            var line = "- `\(v.id)` (\(v.kind)) \(v.title)"
            if let section = v.section { line += " under “\(section)”" }
            line += "\n  Source: \(v.sourcePath)"
            if readsImages, let snap = v.snapshotPath { line += "\n  Snapshot (open it to see the picture): \(snap)" }
            return line
        }.joined(separator: "\n")
        return """


        The plan's visuals (diagrams inline as ```fd-visual id=…``` blocks):
        \(list)

        To raise an issue with a visual, give the change a `visual`: {"visualID": "<id>", "target": "<node or \
        element id, or null>"}, and say in `rationale` and `edit` what should change in it. A round never edits a \
        visual itself; leave `visual` null for every other change.\(readsImages ? "" : " You are given each visual's source, not its picture.")
        """
    }

    /// What the integrator may do with visuals (spec §11, D16): ask for one with a placeholder,
    /// propose an alternate, and never replace a primary, delete a block or edit a revision.
    public static func integrateVisuals(kinds: String, visuals: [VisualCatalogueEntry], requested: [String] = []) -> String {
        var existing = visuals.isEmpty ? "The plan has no visuals yet." :
            "Visuals the plan has: " + visuals.map { "`\($0.id)` (\($0.kind))" }.joined(separator: ", ") + "."
        if !requested.isEmpty {
            existing += " Already asked for: " + requested.map { "`\($0)`" }.joined(separator: ", ")
                + " (leave their placeholders as they are, and don't ask again)."
        }
        return """


        Visuals. \(existing)
        \(kinds)
        Where a diagram would make the plan clearer, you may ask for one: write a placeholder block \
        ```fd-visual id=<new-id> pending``` with a one-line caption where it belongs, and add \
        {"id": "<new-id>", "kind": "<a kind above>", "brief": "<what it shows>", "reason": "<why>"} to `visualRequests`. \
        Ids are lowercase letters, digits, `-`, `.` and `_`. You may propose another way to show an existing visual in \
        `alternates` ({"visualID", "kind", "brief", "reason"}). Never remove or rename an existing ```fd-visual``` block: \
        a round can't delete a visual, replace one, or change which is primary. Send empty lists when you ask for nothing.
        """
    }

    public static func encode(_ c: RoundContext, planFile: String) -> String {
        AgentVocabulary.closing("""
        Turn ALL of the plan at \(planFile) into a comprehensive and granular set of tasks: \
        each task self-contained and self-documenting, so someone who has never read the \
        plan can pick it up and work it. Include unit and end-to-end test obligations in \
        every task's acceptance criteria. Never lose a feature the plan describes.

        \(changeSetInputs(c))

        \(Triage.changeSetRulesText(observedAt: c.observedAt, kinds: c.kinds, calibration: c.calibration))\(visualsCatalogue(c.visuals))\(archCatalogue(c.archKeys))\(steering(c))\(calibrationBlock(c))

        Return only JSON matching the provided schema: `{"changeSet": {...}, "summary": "..."}`.
        """)
    }

    /// The project's estimate calibration, for the rounds that write estimates. Empty without one,
    /// so such a prompt is what it always was.
    static func calibrationBlock(_ c: RoundContext) -> String {
        guard let block = c.calibration?.promptBlock, !block.isEmpty else { return "" }
        return "\n\n" + block
    }

    /// The visuals catalogue encode reads (spec §12): each visual a task may cite, with the files
    /// to open, and the rule for `visualRefs`. Empty for a plan with no visuals, so such a plan's
    /// prompt is what it always was.
    public static func visualsCatalogue(_ visuals: [VisualCatalogueEntry], patch: Bool = false) -> String {
        guard !visuals.isEmpty else { return "" }
        let keep = " In a `replace`, null keeps the task's current `visualRefs`; send `[]` only to drop them."
        let list = visuals.map { v in
            var line = "- `\(v.id)` — \(v.kind)"
            let name = v.caption ?? (v.title.isEmpty ? nil : v.title)
            if let name { line += ": \(name)" }
            if let section = v.section { line += " (under \"\(section)\")" }
            line += "\n  States: " + v.states.joined(separator: ", ")
            line += "\n  Source: \(v.sourcePath)"
            if let snap = v.snapshotPath { line += "\n  Snapshot: \(snap) (an image: open it with your file-reading tool if it reads images)" }
            return line
        }.joined(separator: "\n")
        return """


        Visuals in this plan (diagrams the work must match):
        \(list)

        For each `createTask` that implements one of these visuals, set `visualRefs` to the \
        visuals it implements, each as `{"visualID": "<id>", "states": [...]}` with the states \
        that task must match (an empty list means every state). Cite only ids listed above. \
        FD adds the "Fidelity references" section to the task's description itself, so do not \
        write one. Every other op, and a task that implements no visual, sets `visualRefs` to null.\(patch ? keep : "")
        """
    }

    /// The architecture entries encode and the change-set rounds may cite (plan architecture view
    /// §5), and the rule for `archRefs`. Empty for a plan with no `fd-arch` block, so such a
    /// plan's prompt is what it always was.
    public static func archCatalogue(_ keys: [String], patch: Bool = false) -> String {
        guard !keys.isEmpty else { return "" }
        let keep = " In a `replace`, null keeps the task's current `archRefs`; send `[]` only to drop them."
        return """


        Architecture entries in this plan (the `fd-arch` block's keys, which tasks may cite):
        \(keys.map { "- `\($0)`" }.joined(separator: "\n"))

        For each `createTask`, set `archRefs` to the keys, listed exactly as above, of the entries \
        it implements; citing a module or type covers what is under it. Every other op, and a \
        task that implements no entry, sets `archRefs` to null. Flight Deck stores `archRefs` \
        with the task; do not repeat them in its description.\(patch ? keep : "")
        """
    }

    /// How a plan shows the code it changes (plan architecture view §5): the grammar by a compact
    /// example. Every round that writes or revises plan text carries it.
    public static let archBlockRules = """


    Architecture block. When the plan changes code, the plan carries ONE ```fd-arch``` block in its \
    approach section: a hierarchical diff listing every package, module and symbol the plan adds, \
    removes, modifies or moves. Keep it current in every round that changes the approach. One entry \
    per line, indentation nests; `+` added, `-` removed, `*` modified, `> old → new` moved, no mark \
    for unchanged context. A line starts with a kind word and a space (class, struct, enum, interface, \
    protocol, type, func, method, init, const, let, var, field, case, extension, trait, impl); under a \
    type, `name: Type` (or `name: Old → New` when the type changed) is a member; a bare path is a \
    package, or under a package a module (its path relative to the package). Under a function: `params:` with one line per changed \
    parameter, `returns: Old → New`, and `calls:` with calls that leave the module only (never calls \
    inside it, never unchanged ones except as context). Add ` — comment` only where it says what the \
    line cannot.

    ```fd-arch
    * packages/server
      + src/paginator.mts
        + interface PaginationMetadata
          + total?: number
          * timeout: number → Duration
        + func parse(raw: Record<string, unknown>) → PaginationConfig | null
      * src/cache.mts
        * func executeAction(action, params)
          params:
            + options?: ExecuteOptions
          returns: Promise<unknown> → Promise<PageResult>
          calls:
            + Paginator.execute()
      > src/http/retry.mts → src/net/retry.mts
    ```
    """

    public static func polish(_ c: RoundContext, planFile: String, changeSetFile: String, round: Int,
                               analytics: ShadowAnalytics? = nil) -> String {
        AgentVocabulary.closing("""
        This is polish round \(round). \(rereadAgents(c))Check over each proposed task in \
        \(changeSetFile) super carefully against the plan at \(planFile): does it make \
        sense, is it optimal, could it be better? Revise it. DO NOT OVERSIMPLIFY. DO NOT \
        LOSE FEATURES. Merge duplicates, fill empty descriptions, fix dependencies, and \
        cross-check every task against the plan.\(shadowAnalyticsClause(analytics))

        \(patchRules(changeSetFile))

        \(changeSetInputs(c))

        \(Triage.changeSetRulesText(observedAt: c.observedAt, kinds: c.kinds, calibration: c.calibration))\(visualsCatalogue(c.visuals, patch: true))\(archCatalogue(c.archKeys, patch: true))\(steering(c))\(calibrationBlock(c))

        \(needsAuditBlock)

        \(patchReturn)
        """)
    }

    /// The needs audit (needs spec §3), folded into polish and fresh-eyes so it runs even when
    /// fresh-eyes-and-dedup is off. It reads every task and patches in the needs nobody declared.
    public static let needsAuditBlock = """
        Needs audit — also read every task's title, description, acceptance, labels, and owner \
        lines for human needs nobody declared, and patch them in:
        - A need is something your environment cannot provide and you may not do yourself: \
        secrets you don't have, money-spending infra, accounts, messages to outside parties, \
        and human judgment. These are never needs: reading more code, running tests, or \
        anything an agent can do with the repo and its own tools.
        - Look closely at: an owner line naming a human role, an `external-dependency` label, \
        a real, live, or deployed service, a test API key, someone who signs off or does a \
        security review, "in writing" or "sent to", named instance types or regions, and \
        Business or Enterprise accounts.
        - Add each missing need as a `createTask` with `need` set, `source: inferred`, and \
        `evidence` that is the exact text implying it: quote the task text verbatim. Link \
        each task to it with `addEdge` `from: <task>`, `to: "new:<needTempId>"`, `kind: blocks`. Use \
        `any_of` for "X or Y" inputs.
        - Link a task to an existing need instead of adding a duplicate, and merge two needs \
        that ask for the same input. Remove a declared need only when it plainly isn't one, \
        and give the reason.
        """

    public static func freshEyes(_ c: RoundContext, planFile: String, changeSetFile: String,
                                  analytics: ShadowAnalytics? = nil) -> String {
        AgentVocabulary.closing("""
        You are seeing this plan and its tasks for the first time — a fresh-eyes reviewer, \
        not someone who has been polishing them for rounds. \(rereadAgents(c))Read the plan at \(planFile) \
        and the proposed tasks at \(changeSetFile) fresh: does the change set make sense, is \
        it optimal, could it be better? Revise it. DO NOT OVERSIMPLIFY. DO NOT LOSE \
        FEATURES. Merge duplicates, fill empty descriptions, fix dependencies, and \
        cross-check every task against the plan.\(shadowAnalyticsClause(analytics))

        \(patchRules(changeSetFile))

        \(changeSetInputs(c))

        \(Triage.changeSetRulesText(observedAt: c.observedAt, kinds: c.kinds, calibration: c.calibration))\(visualsCatalogue(c.visuals, patch: true))\(archCatalogue(c.archKeys, patch: true))\(steering(c))\(calibrationBlock(c))

        \(needsAuditBlock)

        \(patchReturn)
        """)
    }

    public static func dedup(_ c: RoundContext, changeSetFile: String, analytics: ShadowAnalytics? = nil) -> String {
        AgentVocabulary.closing("""
        \(rereadAgents(c))Check over ALL proposed tasks at \(changeSetFile); none may be duplicative or \
        excessively overlapping. Merge into canonical tasks, keeping the richer tests and \
        dependencies of whichever duplicate had them.\(shadowAnalyticsClause(analytics))

        \(patchRules(changeSetFile))

        \(changeSetInputs(c))

        \(Triage.changeSetRulesText(observedAt: c.observedAt, kinds: c.kinds, calibration: c.calibration))\(visualsCatalogue(c.visuals, patch: true))\(archCatalogue(c.archKeys, patch: true))\(steering(c))\(calibrationBlock(c))

        \(needsMergeLine)

        \(patchReturn)
        """)
    }

    /// Dedup's one need rule: a shared need is one bead, so duplicates collapse like any task.
    public static let needsMergeLine = """
        Needs are tasks too: merge needs that ask for the same input into one, and point every \
        task that depended on a duplicate at the survivor.
        """

    /// The Revise round (spec §7.5): one patch round on the tasks the reviewer sent back, with the
    /// note. `base` is the review checkpoint's change set — the one `changeSetFile` numbers — so
    /// each chosen task is listed with every op that makes or links it, under its index; `graph`
    /// titles an existing task. The reviewer's edits are locked, and `ReviseScope` refuses a
    /// patch that touches them, so the prompt says so up front rather than spending the
    /// correction turn on it.
    public static func revise(_ c: RoundContext, planFile: String, changeSetFile: String, revision: Revision,
                              base: ChangeSet, graph: GraphSnapshot?) -> String {
        let indexed = Array(base.ops.enumerated())
        let tasks = revision.chosen.map { id -> String in
            let ops = indexed.filter { _, op in
                if case .addEdge(let from, let to, _) = op { return from.wireValue == id || to.wireValue == id }
                return ReviseScope.node(of: op) == id
            }
            let title = ops.lazy.compactMap { reviseTitle($0.element) }.first ?? graph?.beads[id]?.title ?? id
            let lines = ops.map { i, op in
                "  - index \(i)\(revision.locked.contains(i) ? " (locked)" : ""): \(opJSON(op))"
            }
            return (["- `\(id)` — \(title)"] + (lines.isEmpty ? ["  - (no op in the change set yet)"] : lines))
                .joined(separator: "\n")
        }.joined(separator: "\n")
        let locked = revision.locked.sorted().map(String.init).joined(separator: ", ")
        let dropped = revision.droppedSignatures.isEmpty ? ""
            : "\nDropped by the reviewer — do not add back:\n" + revision.droppedSignatures.map { "- \(opJSON($0))" }.joined(separator: "\n")
        return AgentVocabulary.closing("""
        The human reviewing these tasks sent some of them back to you with a note. \(rereadAgents(c))Revise \
        ONLY the tasks listed under "Reviewer requests", as the note asks, against the plan at \(planFile) \
        and the proposed tasks at \(changeSetFile). You may split a task, add tasks and dependencies, \
        and merge a listed task away. DO NOT OVERSIMPLIFY. DO NOT LOSE FEATURES.

        Reviewer requests:
        Note: \(revision.note)
        Tasks:
        \(tasks)\(dropped)

        Locked ops: \(locked.isEmpty ? "none" : locked). The reviewer edited these by hand, and locked ops \
        must not change: never `replace` or `remove` a locked index. Change only the listed tasks' ops and \
        the links that name them, and never add back a task or link the reviewer dropped.

        \(patchRules(changeSetFile))

        \(changeSetInputs(c))

        \(Triage.changeSetRulesText(observedAt: c.observedAt, kinds: c.kinds, calibration: c.calibration))\(visualsCatalogue(c.visuals, patch: true))\(archCatalogue(c.archKeys, patch: true))\(steering(c))\(calibrationBlock(c))

        \(patchReturn)
        """)
    }

    private static func reviseTitle(_ op: ChangeOp) -> String? {
        switch op {
        case .createBead(let b): b.title
        case .followUp(_, _, let title, _, _, _): title
        case .editBead(_, let set, _, _): set.title
        case .reopen, .addEdge: nil
        }
    }

    /// One op as the numbered change set spells it, on one line.
    private static func opJSON(_ op: ChangeOp) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(op)).map { String(decoding: $0, as: UTF8.self) } ?? "\(op)"
    }

    /// How polish, fresh eyes and dedup hand back their work: a patch keyed by the `index` the
    /// numbered change set gives every op (`ChangeSetPatch`), never the whole set retyped.
    static func patchRules(_ changeSetFile: String) -> String {
        """
        Return only your changes, as a patch against \(changeSetFile), where every op sits \
        under its `index`. FD applies the patch and keeps every op you don't name exactly as \
        it is, so never repeat an op you are not changing:
        - `replace`: `{"index": n, "op": {...}}` for each op you revise, with the whole \
          revised op, every field, not only the ones you changed.
        - `remove`: the `index` of each op to drop.
        - `add`: new ops, which go after the rest.
        - `redirect`: `{"from": "new:a", "to": "new:b"}` for each task you merge away into \
          another. Every edge that named `from` names `to` instead; an edge that ends up \
          pointing a task at itself, or repeating another edge, is dropped for you.
        An `index` goes in `replace` or `remove` at most once, never in both. Leave a list \
        empty when you have nothing for it. Existing-task ops (`editTask`, `reopen`, \
        `followUp`) may be revised, but their `pre` must stay exactly what it was; it is not \
        yours to change. FD keeps `graphObservedAt` as it is.
        """
    }

    static let patchReturn = #"Return only JSON matching the provided schema: `{"patch": {"remove": [...], "replace": [...], "add": [...], "redirect": [...]}, "summary": "..."}`."#

    /// The single automatic retry after a polish-family patch fails — it names an op the change
    /// set doesn't have, or what it makes fails validation. Resumed in the same session, and the
    /// whole patch again, still against the numbered change set: FD applies the answer to that
    /// same base, so a patch of only the fixes would lose the rest of the round's work.
    public static func patchCorrection(problems: [String], changeSetFile: String) -> String {
        let list = problems.map { "- \($0)" }.joined(separator: "\n")
        return AgentVocabulary.closing("""
        Your patch failed validation:
        \(list)

        Return the complete corrected patch, every change you meant to make and not only the \
        fixes, still against the numbered change set at \(changeSetFile) and under the same \
        rules as before.

        \(patchReturn)
        """)
    }

    /// The single automatic retry after an encode change set fails
    /// validation — resumed in the same session. Not `Triage.correctionPrompt`: that one asks
    /// for a "recommendation", which a change-set seat never gave, and a model told to return
    /// something it doesn't recognise is one more way to spend the only retry on confusion.
    public static func changeSetCorrection(errors: [ValidationError], observedAt: Date) -> String {
        let list = errors.map { "- \($0.message)" }.joined(separator: "\n")
        return AgentVocabulary.closing("""
        Your change set failed validation:
        \(list)

        Return the complete corrected change set — every op, not just the ones you fixed — \
        that fixes every error above, under the same change-set rules as before. Set \
        changeSet.graphObservedAt to exactly "\(IntakeJSON.string(from: observedAt))".

        Return only JSON matching the provided schema: `{"changeSet": {...}, "summary": "..."}`.
        """)
    }

    /// Decodes one round's structured output. `IntakeJSON.decoder` handles both ISO8601
    /// date forms `ChangeSetOutput` needs; wrapping the failure in `Malformed` (rather than
    /// letting `DecodingError` surface raw) mirrors `Triage.decode`, since callers on both
    /// sides of the pipeline treat "not JSON matching the schema" the same way.
    public static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try IntakeJSON.decoder.decode(T.self, from: data)
        } catch {
            throw Malformed(why: "not \(T.self) JSON: \(error)")
        }
    }
}
